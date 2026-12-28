// Readiness requests are independent of the pooled benchmark connections.
import http from "node:http";
import net from "node:net";

export function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      srv.close(() => resolve(addr.port));
    });
    srv.on("error", reject);
  });
}

export function readinessOptions(port, bodyStr) {
  return {
    hostname: "127.0.0.1",
    port,
    path: "/",
    method: "POST",
    agent: false,
    headers: {
      "content-type": "application/json",
      "content-length": Buffer.byteLength(bodyStr),
      connection: "close",
    },
  };
}

export function rpcCall(port, bodyStr) {
  return new Promise((resolve, reject) => {
    const req = http.request(readinessOptions(port, bodyStr), (res) => {
      let data = "";
      res.setEncoding("utf8");
      res.on("error", reject);
      res.on("data", (chunk) => (data += chunk));
      res.on("end", () => resolve({ status: res.statusCode, body: data }));
    });
    req.on("error", reject);
    req.setTimeout(5000, () => req.destroy(new Error("RPC readiness timeout")));
    req.write(bodyStr);
    req.end();
  });
}
