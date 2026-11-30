/// The header that marks the SDK's own upload requests. The resource
/// tracker skips any request that carries it, so an upload never records
/// itself as a resource and never feeds the next upload. The SDK removes
/// the header before the request is sent.
const String internalRequestHeader = 'x-oodle-internal-request';
