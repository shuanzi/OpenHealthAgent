// Instrument the transport used by the application without logging URLs or headers.
const nativeFetch = globalThis.fetch;
globalThis.fetch = (target, options) => {
  const url = new URL(target);
  if (url.origin !== "http://health-server.railway.internal:8787" || options?.redirect !== "error") {
    process.stderr.write("rw1-unexpected-egress\n");
    throw new Error("synthetic worker egress denied");
  }
  return nativeFetch(target, options);
};
