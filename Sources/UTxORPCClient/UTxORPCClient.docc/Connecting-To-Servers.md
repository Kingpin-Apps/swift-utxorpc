# Connecting to servers

Describe where a server listens, then make calls for one block of work or over a connection
you keep.

## Overview

A ``UTxORPCEndpoint`` says where the server is, whether to use TLS, which headers to send on
every call, and which API version the server speaks.

### A local cardano-node

cardano-node 11.x serves UTxO RPC when its config has `"EnableRpc": true`. Node 11.1.x listens
only on a Unix socket, `rpc.sock`, next to `node.socket`:

```swift
let endpoint = UTxORPCEndpoint.unixSocket("/opt/cardano/mainnet/socket/rpc.sock")
```

### A hosted server

Give ``UTxORPCEndpoint/init(url:headers:apiVersion:)`` a URL:

- `https://host[:port]` connects over TLS, on port 443 by default.
- `http://host[:port]` connects in plaintext, on port 80 by default.
- `unix:///path/to/rpc.sock` connects to a Unix socket.

Hosted providers usually want an API key header. Demeter's is `dmtr-api-key`:

```swift
let endpoint = try UTxORPCEndpoint(
    url: URL(string: "https://cardano-mainnet.utxorpc-m1.demeter.run")!,
    headers: ["dmtr-api-key": apiKey]
)
```

Keep API keys out of source code; read them from the environment or the Keychain.

### One block of calls

``withUTxORPCClient(endpoint:isolation:_:)`` connects, runs your closure with a
``UTxORPCClient/UTxORPCClient``, and closes the connection when the closure returns:

```swift
let params = try await withUTxORPCClient(endpoint: endpoint) { client in
    try await client.query.readParams(Utxorpc_V1beta_Query_ReadParamsRequest())
}
print(params.values.cardano.maxTxSize)
```

### A connection you keep

Each new connection costs a round trip, and over TLS a handshake as well. To make many calls,
keep a ``UTxORPCConnection``. It connects on the first call, reconnects on its own if the
server goes away, and shares one HTTP/2 connection between all calls. Against Demeter, ten
`ReadTip` calls took 1.5 s over one connection and 5.7 s with a connection each.

```swift
let connection = try UTxORPCConnection(endpoint: endpoint)
let tip = try await connection.client.sync.readTip(Utxorpc_V1beta_Sync_ReadTipRequest())
// ...
await connection.close()
```

``UTxORPCConnection/close()`` lets calls in flight finish. Calls that are still waiting for a
connection get 5 seconds, then fail.

### Time limits and quiet connections

Calls have no time limit unless you set one, so a server that accepts a call and never answers
keeps it waiting:

```swift
var options = CallOptions.defaults
options.timeout = .seconds(30)
let tip = try await client.sync.readTip(Utxorpc_V1beta_Sync_ReadTipRequest(), options: options)
```

When the timeout of a `SubmitTx` expires, or its connection fails, the server may still have
accepted the transaction. Look it up on chain before you submit another one.

A connection can also go silent without closing, for example behind a relay that lost its other
end. The client asks a quiet connection for a sign of life at
``UTxORPCEndpoint/keepaliveInterval``, a little over 5 minutes by default, and closes it when no
answer comes. Its calls fail, and later calls open a new connection. A call made just as that
happens can fail too, so be ready to repeat it.

### Calls that share a connection

All calls of a ``UTxORPCConnection`` depend on the one HTTP/2 connection. A protocol error or an
oversized answer header closes it, with every call and stream open on it. The client accepts
256 KiB of headers, which includes the text of a failed call, in at most 5 continuation frames;
a server that splits a long text into more, smaller frames still ends the connection. To keep a
long-lived `FollowTip` apart from calls whose errors can be long, such as `SubmitTx` and
`EvalTx`, give those calls a connection of their own with
``withUTxORPCClient(endpoint:isolation:_:)``.

### Building requests

The generated messages are value types with a `with` builder:

```swift
let page = try await client.query.searchUtxos(.with {
    $0.predicate.match.cardano.address.exactAddress = addressBytes
    $0.maxItems = 100
})
for item in page.items {
    print(item.txoRef.hash, item.txoRef.index, item.nativeBytes.count)
}
```

A call the server doesn't implement throws `RPCError` with code `.unimplemented`. See
<doc:Server-Differences> for what each server answers.
