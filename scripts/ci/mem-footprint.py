#!/usr/bin/env python3
"""The physical footprint of a macOS process, in KB.

The footprint is the memory that the system charges to a process, and iOS
ends an app by it. The resident size of ps also has pages that the process
gave back for reuse and clean pages of files. It was 2 to 3 times the
footprint on the iOS simulator, and it differed much between two equal
runs. The kernel gives the footprint (proc_pid_rusage), to a process of
the same user, with no root, and does not stop the process.

Usage: mem-footprint.py <pid>
Prints the footprint, or nothing and fails when the process is gone.
"""
import ctypes
import sys

RUSAGE_INFO_V0 = 0


class RUsageInfo(ctypes.Structure):
    # struct rusage_info_v0 in <sys/resource.h>. The sizes are in bytes.
    _fields_ = [('uuid', ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in (
            'user_time',
            'system_time',
            'pkg_idle_wkups',
            'interrupt_wkups',
            'pageins',
            'wired_size',
            'resident_size',
            'phys_footprint',
            'proc_start_abstime',
            'proc_exit_abstime',
        )
    ]


def main():
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    info = RUsageInfo()
    if libproc.proc_pid_rusage(int(sys.argv[1]), RUSAGE_INFO_V0, ctypes.byref(info)) != 0:
        sys.exit(1)
    print(info.phys_footprint // 1024)


if __name__ == '__main__':
    main()
