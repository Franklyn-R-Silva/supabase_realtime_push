// Joins realtime:push:<topic> as a private channel, as the service does with
// start(privateChannel: true), and waits for one broadcast. Prints "joined"
// once the join is accepted. Exits 0 on a broadcast, 2 on a refused join, 1
// after 30 s without either. e2e.sh runs it in Docker:
//   deno run --allow-net - <Supabase URL> <publishable key> <topic> <private_join.ts
const [url, key, topic] = Deno.args;
// As Phoenix.join: only the legacy anon key is a JWT, sent as access_token.
const jwt = key.startsWith("eyJ") && key.split(".").length === 3;
const socket = new WebSocket(
  `${url.replace(/^http/, "ws")}/realtime/v1/websocket?apikey=${encodeURIComponent(key)}&vsn=1.0.0`,
);
socket.onopen = () =>
  socket.send(JSON.stringify({
    topic: `realtime:push:${topic}`,
    event: "phx_join",
    payload: {
      config: { broadcast: { self: false }, presence: { key: "" }, private: true },
      ...(jwt ? { access_token: key } : {}),
    },
    ref: "1",
    join_ref: "1",
  }));
socket.onmessage = (event) => {
  const frame = JSON.parse(event.data);
  if (frame.event === "phx_reply" && frame.ref === "1") {
    if (frame.payload.status !== "ok") {
      console.log(`refused: ${JSON.stringify(frame.payload)}`);
      Deno.exit(2);
    }
    console.log("joined");
  } else if (frame.event === "broadcast") {
    console.log("broadcast");
    Deno.exit(0);
  }
};
socket.onerror = () => console.log("socket error");
setTimeout(() => {
  console.log("nothing within 30 s");
  Deno.exit(1);
}, 30_000);
