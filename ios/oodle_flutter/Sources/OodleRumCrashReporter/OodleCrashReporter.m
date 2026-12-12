#import "OodleCrashReporter.h"

#import <execinfo.h>
#import <fcntl.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <signal.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <sys/ucontext.h>
#import <time.h>
#import <unistd.h>
#if __has_feature(ptrauth_calls)
#import <ptrauth.h>
#endif

static NSString *const kExceptionFile = @"crash-exception.json";
static NSString *const kSignalFile = @"crash-signal.txt";
/// Written by the hang watchdog while the main thread is blocked.
static NSString *const kHangFile = @"crash-hang.json";

static const int kSignals[] = {SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS};
static const int kSignalCount = sizeof(kSignals) / sizeof(kSignals[0]);

// The signal handler may only use async-signal-safe calls, so the file
// path is prepared before any signal arrives.
static char gSignalPath[1024];
static struct sigaction gPrevious[NSIG];
/// Set when the uncaught NSException handler wrote its report. The abort()
/// that follows then writes no signal crash.
static volatile sig_atomic_t gHandled = 0;
static NSUncaughtExceptionHandler *gPreviousExceptionHandler = NULL;
static NSString *gDirectory = nil;
static BOOL gInstalled = NO;

static void WriteAll(int fd, const char *s)
{
  size_t len = strlen(s);
  while (len > 0) {
    ssize_t n = write(fd, s, len);
    if (n <= 0) return;
    s += n;
    len -= (size_t)n;
  }
}

static void WriteNumber(int fd, long value)
{
  char buf[24];
  int i = (int)sizeof(buf) - 1;
  buf[i] = '\0';
  BOOL negative = value < 0;
  unsigned long v = negative ? (unsigned long)(-value) : (unsigned long)value;
  do {
    buf[--i] = (char)('0' + (v % 10));
    v /= 10;
  } while (v > 0 && i > 1);
  if (negative) buf[--i] = '-';
  WriteAll(fd, &buf[i]);
}

/// A stack overflow fills the stack of its thread, and a handler that runs
/// there cannot start: the crash was lost. The handler runs on this stack
/// instead (SA_ONSTACK). Each thread needs its own; the main thread and the
/// thread that installs the handler get one. A thread that already has one
/// (another crash reporter can set one) keeps it. The size leaves room for the
/// handler of a crash reporter that runs after this one.
static const size_t kSignalStackSize = 256 * 1024;

static void InstallSignalStack(void)
{
  stack_t current;
  if (sigaltstack(NULL, &current) != 0) return;
  if (!(current.ss_flags & SS_DISABLE) && current.ss_sp != NULL) return;
  void *memory = calloc(1, kSignalStackSize);
  if (memory == NULL) return;
  stack_t stack;
  stack.ss_sp = memory;
  stack.ss_size = kSignalStackSize;
  stack.ss_flags = 0;
  if (sigaltstack(&stack, NULL) != 0) free(memory);
}

static uintptr_t StripPointer(uintptr_t address)
{
#if __has_feature(ptrauth_calls)
  return (uintptr_t)ptrauth_strip((void *)address, ptrauth_key_return_address);
#else
  return address;
#endif
}

static int StackFromRegisters(uintptr_t pc, uintptr_t fp, uintptr_t sp, uintptr_t lr, uintptr_t top, void **frames, int max);

/// The stack of the interrupted code, from the signal context: its program
/// counter, then the return address of each frame on the frame pointer
/// chain. backtrace() walks from the handler instead, and on the signal
/// stack its frames are outside the thread stack, so it found none. The
/// walk reads only the live stack, from the interrupted stack pointer up
/// to the top of the thread stack, with each frame above the last.
static int StackFromContext(void *context, void **frames, int max)
{
  if (context == NULL || max <= 0) return 0;
  _STRUCT_MCONTEXT *mc = ((ucontext_t *)context)->uc_mcontext;
  if (mc == NULL) return 0;
#if defined(__arm64__)
  uintptr_t pc = StripPointer((uintptr_t)arm_thread_state64_get_pc(mc->__ss));
  uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(mc->__ss);
  uintptr_t sp = (uintptr_t)arm_thread_state64_get_sp(mc->__ss);
  // A leaf function keeps its return address in the link register and
  // saves no frame, so its caller is not on the frame pointer chain.
  uintptr_t lr = StripPointer((uintptr_t)arm_thread_state64_get_lr(mc->__ss));
#elif defined(__x86_64__)
  uintptr_t pc = (uintptr_t)mc->__ss.__rip;
  uintptr_t fp = (uintptr_t)mc->__ss.__rbp;
  uintptr_t sp = (uintptr_t)mc->__ss.__rsp;
  uintptr_t lr = 0;
#else
  return 0;
#endif
  return StackFromRegisters(pc, fp, sp, lr, (uintptr_t)pthread_get_stackaddr_np(pthread_self()), frames, max);
}

/// The stack from the registers of a thread: its program counter, then the
/// return address of each frame on the frame pointer chain. [top] is the
/// top of the stack of the thread, or 0 when it is not known.
static int StackFromRegisters(uintptr_t pc, uintptr_t fp, uintptr_t sp, uintptr_t lr, uintptr_t top, void **frames, int max)
{
  if (max <= 0) return 0;
  int count = 0;
  frames[count++] = (void *)pc;
  bool fpValid = fp >= sp && fp + 2 * sizeof(uintptr_t) <= top && (fp % sizeof(uintptr_t)) == 0;
  uintptr_t firstReturn = fpValid ? StripPointer(((uintptr_t *)fp)[1]) : 0;
  if (lr != 0 && lr != pc && lr != firstReturn && count < max) frames[count++] = (void *)lr;
  while (count < max && fp >= sp && fp + 2 * sizeof(uintptr_t) <= top && (fp % sizeof(uintptr_t)) == 0) {
    uintptr_t *record = (uintptr_t *)fp;
    uintptr_t next = record[0];
    uintptr_t ret = StripPointer(record[1]);
    if (ret == 0) break;
    frames[count++] = (void *)ret;
    if (next <= fp) break;
    fp = next;
  }
  return count;
}

static void OodleSignalHandler(int sig, siginfo_t *info, void *context);

/// The program counter of the interrupted code, or 0.
static uintptr_t ContextPC(void *context)
{
  if (context == NULL) return 0;
  _STRUCT_MCONTEXT *mc = ((ucontext_t *)context)->uc_mcontext;
  if (mc == NULL) return 0;
#if defined(__arm64__)
  return StripPointer((uintptr_t)arm_thread_state64_get_pc(mc->__ss));
#elif defined(__x86_64__)
  return (uintptr_t)mc->__ss.__rip;
#else
  return 0;
#endif
}

/// A fault that the earlier handler returned from, with the instruction
/// unchanged. When the same thread faults again at the same instruction
/// and address soon after, the earlier handler did not fix the fault: the
/// instruction runs again and faults again, and without the default
/// action the app would loop in the handlers. A fault that comes again
/// later is a new fault (a probe that runs again), so it goes to the
/// earlier handler again. Each thread has its own slot, so the faults of
/// two threads cannot hide the loop of one of them.
typedef struct {
  _Atomic(uintptr_t) thread;
  volatile uintptr_t pc;
  volatile uintptr_t address;
  volatile uint64_t at;
} FaultSlot;

#define kFaultSlots 16
static FaultSlot gFaults[kFaultSlots];

/// The time within which a fault that comes again is the same fault that
/// runs again.
static const uint64_t kLoopNanos = 100ull * 1000 * 1000;
static mach_timebase_info_data_t gTimebase;

static uint64_t NowNanos(void)
{
  uint64_t t = mach_absolute_time();
  if (gTimebase.denom == 0) return t;
  return t / gTimebase.denom * gTimebase.numer;
}

/// The slot of the current thread. A thread without one takes a free
/// slot, or else the slot that its id selects.
static FaultSlot *SlotOfThread(uintptr_t thread)
{
  for (int i = 0; i < kFaultSlots; i++) {
    if (atomic_load(&gFaults[i].thread) == thread) return &gFaults[i];
  }
  for (int i = 0; i < kFaultSlots; i++) {
    uintptr_t expected = 0;
    if (atomic_compare_exchange_strong(&gFaults[i].thread, &expected, thread)) return &gFaults[i];
  }
  FaultSlot *slot = &gFaults[(thread >> 4) % kFaultSlots];
  slot->at = 0;
  atomic_store(&slot->thread, thread);
  return slot;
}

/// True when the earlier handler returned from this fault and the fault
/// came again at once.
static bool IsFaultLoop(FaultSlot *slot, uintptr_t pc, uintptr_t address)
{
  return slot->at != 0 && slot->pc == pc && slot->address == address && NowNanos() - slot->at < kLoopNanos;
}

static void WriteSignalFile(int sig, void *context)
{
  // An uncaught NSException ends in abort(); its report is already written.
  if (gHandled) return;
  int fd = open(gSignalPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return;
  WriteAll(fd, "signal ");
  WriteNumber(fd, sig);
  WriteAll(fd, "\ntime ");
  WriteNumber(fd, (long)time(NULL));
  WriteAll(fd, "\n");
  void *frames[66];
  int skip = 0;
  int count = StackFromContext(context, frames, 64);
  if (count <= 1) {
    count = backtrace(frames, 66);
    // The first two frames are this handler and _sigtramp, which every
    // signal crash shares. The issue of a crash is named from its top
    // frame, so the stack starts at the code the signal interrupted.
    skip = count > 2 ? 2 : 0;
  }
  backtrace_symbols_fd(frames + skip, count - skip, fd);
  close(fd);
}

/// Ends the process with the default action of the signal.
static void EndWithDefault(int sig)
{
  struct sigaction dfl;
  memset(&dfl, 0, sizeof(dfl));
  dfl.sa_handler = SIG_DFL;
  sigemptyset(&dfl.sa_mask);
  sigaction(sig, &dfl, NULL);
  raise(sig);
}

/// True when this handler is still the action of the signal.
static bool StillInstalled(int sig)
{
  struct sigaction current;
  if (sigaction(sig, NULL, &current) != 0) return false;
  return (current.sa_flags & SA_SIGINFO) && current.sa_sigaction == OodleSignalHandler;
}

static void OodleSignalHandler(int sig, siginfo_t *info, void *context)
{
  struct sigaction *previous = &gPrevious[sig];
  bool hasPrevious = (previous->sa_flags & SA_SIGINFO)
                         ? previous->sa_sigaction != NULL
                         : (previous->sa_handler != SIG_DFL && previous->sa_handler != SIG_IGN);
  uintptr_t pc = ContextPC(context);
  uintptr_t address = info != NULL ? (uintptr_t)info->si_addr : 0;
  bool sentBySoftware = info != NULL && info->si_code == SI_USER;
  FaultSlot *slot = SlotOfThread((uintptr_t)pthread_self());

  // This handler ends the process: no handler had the signal before, or
  // the earlier handler returned from the same fault and it came again.
  if (!hasPrevious || IsFaultLoop(slot, pc, address)) {
    slot->at = 0;
    WriteSignalFile(sig, context);
    EndWithDefault(sig);
    return;
  }

  // The earlier handler (another crash reporter, a VM, a memory probe)
  // gets the signal. The crash is written first: a crash reporter there
  // can end the process itself, and then this report is still on disk.
  WriteSignalFile(sig, context);
  if (previous->sa_flags & SA_SIGINFO) {
    previous->sa_sigaction(sig, info, context);
  } else {
    previous->sa_handler(sig);
  }

  // The earlier handler returned. Keep the crash when the process still
  // ends: abort() ends it after the handlers of SIGABRT return, and a
  // handler that removed this one from a fault expects the fault to run
  // again into the default action.
  if (sig == SIGABRT || (!sentBySoftware && !StillInstalled(sig))) return;
  // Otherwise the process can go on: the earlier handler dealt with the
  // signal, and a crash file would report a crash at the next start. A
  // fault that it did not fix comes again at once, and is written then.
  unlink(gSignalPath);
  if (!sentBySoftware && ContextPC(context) == pc) {
    slot->pc = pc;
    slot->address = address;
    slot->at = NowNanos();
  } else {
    // A signal from kill() or raise() does not come again by itself, and
    // a handler that moved the interrupted code on (a VM turns a fault
    // into an exception of its own) does not run the instruction again.
    slot->at = 0;
  }
}

// MARK: - Mach exceptions
//
// A crash reporter that started before this one can take the Mach
// exception of a fault (the kernel sends it before any signal), and then
// put back the signal handlers that it found at its start. The handler of
// this SDK, installed later, never runs. So when another handler holds the
// exception port of the task, this SDK takes the port too. It writes the
// crash, gives the port back to the earlier handler, and lets the thread
// fault again: the exception then goes to the earlier handler as if this
// SDK was not there. Where no earlier handler holds the port, the signal
// handler above does the work, as before.

#pragma pack(push, 4)
typedef struct {
  mach_msg_header_t head;
  mach_msg_body_t body;
  mach_msg_port_descriptor_t thread;
  mach_msg_port_descriptor_t task;
  NDR_record_t ndr;
  exception_type_t exception;
  mach_msg_type_number_t codeCount;
  int64_t code[2];
  char padding[512];
} OodleMachRequest;

typedef struct {
  mach_msg_header_t head;
  NDR_record_t ndr;
  kern_return_t result;
} OodleMachReply;
#pragma pack(pop)

/// The exceptions that this SDK reports, as a mask.
#define kMachMask (EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION | EXC_MASK_ARITHMETIC | EXC_MASK_BREAKPOINT)
#define kMachMaxPorts 14

typedef struct {
  exception_mask_t masks[kMachMaxPorts];
  mach_port_t ports[kMachMaxPorts];
  exception_behavior_t behaviors[kMachMaxPorts];
  thread_state_flavor_t flavors[kMachMaxPorts];
  mach_msg_type_number_t count;
} MachPorts;

static MachPorts gMachPrevious;
static mach_port_t gMachPort = MACH_PORT_NULL;
static exception_mask_t gMachOurMask = 0;
static _Atomic(int) gMachDone = 0;

/// The signal that the kernel makes from an exception.
static int SignalOfException(exception_type_t exception, int64_t code)
{
  switch (exception) {
    case EXC_BAD_ACCESS: return code == KERN_INVALID_ADDRESS ? SIGSEGV : SIGBUS;
    case EXC_BAD_INSTRUCTION: return SIGILL;
    case EXC_ARITHMETIC: return SIGFPE;
    case EXC_BREAKPOINT: return SIGTRAP;
    default: return SIGABRT;
  }
}

/// Writes the crash file for a thread that took an exception.
static void WriteMachFile(int sig, thread_t thread)
{
  if (gHandled) return;
  int fd = open(gSignalPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return;
  WriteAll(fd, "signal ");
  WriteNumber(fd, sig);
  WriteAll(fd, "\ntime ");
  WriteNumber(fd, (long)time(NULL));
  WriteAll(fd, "\n");
  void *frames[66];
  int count = 0;
#if defined(__arm64__)
  arm_thread_state64_t state;
  mach_msg_type_number_t size = ARM_THREAD_STATE64_COUNT;
  if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &size) == KERN_SUCCESS) {
    pthread_t pthread = pthread_from_mach_thread_np(thread);
    uintptr_t top = pthread != NULL ? (uintptr_t)pthread_get_stackaddr_np(pthread) : 0;
    count = StackFromRegisters(StripPointer((uintptr_t)arm_thread_state64_get_pc(state)),
                               (uintptr_t)arm_thread_state64_get_fp(state),
                               (uintptr_t)arm_thread_state64_get_sp(state),
                               StripPointer((uintptr_t)arm_thread_state64_get_lr(state)),
                               top, frames, 64);
  }
#elif defined(__x86_64__)
  x86_thread_state64_t state;
  mach_msg_type_number_t size = x86_THREAD_STATE64_COUNT;
  if (thread_get_state(thread, x86_THREAD_STATE64, (thread_state_t)&state, &size) == KERN_SUCCESS) {
    pthread_t pthread = pthread_from_mach_thread_np(thread);
    uintptr_t top = pthread != NULL ? (uintptr_t)pthread_get_stackaddr_np(pthread) : 0;
    count = StackFromRegisters((uintptr_t)state.__rip, (uintptr_t)state.__rbp, (uintptr_t)state.__rsp, 0, top, frames, 64);
  }
#endif
  if (count > 0) backtrace_symbols_fd(frames, count, fd);
  close(fd);
}

/// Gives the exception ports back to the handlers that held them.
static void RestoreMachPorts(void)
{
  for (mach_msg_type_number_t i = 0; i < gMachPrevious.count; i++) {
    exception_mask_t mask = gMachPrevious.masks[i] & gMachOurMask;
    if (mask == 0) continue;
    task_set_exception_ports(mach_task_self(), mask, gMachPrevious.ports[i], gMachPrevious.behaviors[i], gMachPrevious.flavors[i]);
  }
}

static void *MachThread(void *unused)
{
  (void)unused;
  pthread_setname_np("oodle-rum-mach");
  // A fault of this thread must not come back here.
  thread_set_exception_ports(mach_thread_self(), kMachMask, MACH_PORT_NULL, EXCEPTION_DEFAULT, THREAD_STATE_NONE);
  for (;;) {
    OodleMachRequest request;
    memset(&request, 0, sizeof(request));
    kern_return_t kr = mach_msg(&request.head, MACH_RCV_MSG | MACH_RCV_LARGE, 0, sizeof(request), gMachPort, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
      // A message that is too large is not an exception of the kernel.
      if (kr == MACH_RCV_TOO_LARGE) continue;
      return NULL;
    }
    // Only the first exception is ours. The earlier handlers hold the ports
    // after that, so a later message came before the ports were back.
    int expected = 0;
    if (atomic_compare_exchange_strong(&gMachDone, &expected, 1)) {
      WriteMachFile(SignalOfException(request.exception, request.codeCount > 0 ? request.code[0] : 0), request.thread.name);
      RestoreMachPorts();
    }
    // The thread runs the same instruction again and faults again. Its
    // exception goes to the handler that held the port before this SDK.
    OodleMachReply reply;
    memset(&reply, 0, sizeof(reply));
    reply.head.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(request.head.msgh_bits), 0);
    reply.head.msgh_remote_port = request.head.msgh_remote_port;
    reply.head.msgh_local_port = MACH_PORT_NULL;
    reply.head.msgh_size = sizeof(reply);
    reply.head.msgh_id = request.head.msgh_id + 100;
    reply.ndr = NDR_record;
    reply.result = KERN_SUCCESS;
    mach_msg(&reply.head, MACH_SEND_MSG, sizeof(reply), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
  }
}

static bool IsDebugged(void)
{
  struct kinfo_proc info;
  size_t size = sizeof(info);
  int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  memset(&info, 0, sizeof(info));
  if (sysctl(name, 4, &info, &size, NULL, 0) != 0) return false;
  return (info.kp_proc.p_flag & P_TRACED) != 0;
}

/// Takes the exception port for the exceptions that another handler holds.
static void InstallMachHandler(void)
{
  // A debugger holds the ports on purpose, and stops the process itself.
  if (IsDebugged()) return;
  MachPorts previous;
  memset(&previous, 0, sizeof(previous));
  previous.count = kMachMaxPorts;
  if (task_get_exception_ports(mach_task_self(), kMachMask, previous.masks, &previous.count, previous.ports, previous.behaviors, previous.flavors) != KERN_SUCCESS) return;
  exception_mask_t mask = 0;
  for (mach_msg_type_number_t i = 0; i < previous.count; i++) {
    if (previous.ports[i] != MACH_PORT_NULL && previous.ports[i] != MACH_PORT_DEAD) mask |= previous.masks[i] & kMachMask;
  }
  // No other handler holds a port: the signal handler is enough.
  if (mask == 0) return;
  mach_port_t port = MACH_PORT_NULL;
  if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) return;
  if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
    mach_port_deallocate(mach_task_self(), port);
    return;
  }
  gMachPrevious = previous;
  gMachPort = port;
  gMachOurMask = mask;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_t thread;
  int started = pthread_create(&thread, &attr, MachThread, NULL);
  pthread_attr_destroy(&attr);
  if (started != 0) {
    mach_port_deallocate(mach_task_self(), port);
    gMachPort = MACH_PORT_NULL;
    return;
  }
  if (task_set_exception_ports(mach_task_self(), mask, port, EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES, THREAD_STATE_NONE) != KERN_SUCCESS) {
    // The thread waits on a port that no exception comes to.
    gMachOurMask = 0;
  }
}

static void OodleExceptionHandler(NSException *exception)
{
  gHandled = 1;
  @try {
    NSDictionary *crash = @{
      @"timestamp" : @((long long)([[NSDate date] timeIntervalSince1970] * 1000)),
      @"type" : exception.name ?: @"NSException",
      @"message" : exception.reason ?: exception.name ?: @"",
      @"stack" : [exception.callStackSymbols componentsJoinedByString:@"\n"] ?: @"",
      @"source" : @"ios",
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:crash options:0 error:nil];
    [data writeToFile:[gDirectory stringByAppendingPathComponent:kExceptionFile] atomically:YES];
  } @catch (__unused NSException *ignored) {
  }
  if (gPreviousExceptionHandler) gPreviousExceptionHandler(exception);
}

static NSString *SignalName(int sig)
{
  switch (sig) {
    case SIGABRT: return @"SIGABRT";
    case SIGBUS: return @"SIGBUS";
    case SIGFPE: return @"SIGFPE";
    case SIGILL: return @"SIGILL";
    case SIGSEGV: return @"SIGSEGV";
    case SIGTRAP: return @"SIGTRAP";
    case SIGSYS: return @"SIGSYS";
    default: return [NSString stringWithFormat:@"SIG%d", sig];
  }
}

@implementation OodleCrashReporter

// Swift cannot catch an NSException, and one that leaves these methods
// ends the app. So each public method catches it here and gives the
// value of "no crash capture".
+ (BOOL)installWithDirectory:(NSString *)directory
{
  @try {
    return [self installUnsafeWithDirectory:directory];
  } @catch (__unused NSException *ignored) {
    return NO;
  }
}

+ (nullable NSString *)consumeWithDirectory:(NSString *)directory
{
  @try {
    return [self consumeUnsafeWithDirectory:directory];
  } @catch (__unused NSException *ignored) {
    return nil;
  }
}

+ (BOOL)installUnsafeWithDirectory:(NSString *)directory
{
  @synchronized(self) {
    if (gInstalled) return YES;
    gDirectory = [directory copy];
    NSString *signalPath = [directory stringByAppendingPathComponent:kSignalFile];
    strlcpy(gSignalPath, signalPath.fileSystemRepresentation, sizeof(gSignalPath));

    gPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(&OodleExceptionHandler);

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = OodleSignalHandler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    mach_timebase_info(&gTimebase);
    for (int i = 0; i < kSignalCount; i++) {
      int sig = kSignals[i];
      struct sigaction current;
      if (sigaction(sig, NULL, &current) != 0) continue;
      // The app ignores this signal (a probe of a system call can need
      // that). A handler here would end the app where it goes on today.
      if (!(current.sa_flags & SA_SIGINFO) && current.sa_handler == SIG_IGN) continue;
      gPrevious[sig] = current;
      sigaction(sig, &action, NULL);
    }
    InstallMachHandler();
    InstallSignalStack();
    if (![NSThread isMainThread]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        InstallSignalStack();
      });
    }
    gInstalled = YES;
    return YES;
  }
}

+ (nullable NSString *)consumeUnsafeWithDirectory:(NSString *)directory
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *exceptionPath = [directory stringByAppendingPathComponent:kExceptionFile];
  NSString *signalPath = [directory stringByAppendingPathComponent:kSignalFile];
  NSString *result = nil;

  NSString *exception = [NSString stringWithContentsOfFile:exceptionPath encoding:NSUTF8StringEncoding error:nil];
  if (exception.length > 0) {
    result = exception;
  } else {
    NSString *raw = [NSString stringWithContentsOfFile:signalPath encoding:NSUTF8StringEncoding error:nil];
    if (raw.length > 0) {
      int sig = 0;
      double when = [[NSDate date] timeIntervalSince1970];
      NSMutableArray<NSString *> *frames = [NSMutableArray array];
      for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"signal "]) {
          sig = [[line substringFromIndex:7] intValue];
        } else if ([line hasPrefix:@"time "]) {
          when = [[line substringFromIndex:5] doubleValue];
        } else if (line.length > 0) {
          [frames addObject:line];
        }
      }
      NSString *name = SignalName(sig);
      NSDictionary *crash = @{
        @"timestamp" : @((long long)(when * 1000)),
        @"type" : name,
        @"message" : [NSString stringWithFormat:@"Application crashed with %@", name],
        @"stack" : [frames componentsJoinedByString:@"\n"],
        @"source" : @"ios",
      };
      NSData *data = [NSJSONSerialization dataWithJSONObject:crash options:0 error:nil];
      result = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    }
  }
  // A crash while the main thread was blocked is the reason that the app
  // ended, so the hang counts only when there is no crash.
  NSString *hangPath = [directory stringByAppendingPathComponent:kHangFile];
  if (result == nil) {
    NSString *hang = [NSString stringWithContentsOfFile:hangPath encoding:NSUTF8StringEncoding error:nil];
    if (hang.length > 0) result = hang;
  }
  [fm removeItemAtPath:hangPath error:nil];
  [fm removeItemAtPath:exceptionPath error:nil];
  [fm removeItemAtPath:signalPath error:nil];
  return result;
}

@end
