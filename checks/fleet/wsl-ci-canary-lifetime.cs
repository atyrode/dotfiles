public static class WslCiCanaryLifetimeTest {
  public static void Run(string stop, int lastSlotSeconds, int lifetimeSeconds) {
    var reservation = new TcpListener(IPAddress.Loopback, 0);
    reservation.Start();
    int port = ((IPEndPoint)reservation.LocalEndpoint).Port;
    reservation.Stop();
    long now = 0;
    var ready = new ManualResetEventSlim();
    var task = System.Threading.Tasks.Task.Run(() => WslCiCanary.Run(
      "127.0.0.1", "::1", "127.0.0.1", "::1", port, stop, lifetimeSeconds, () => {
        long elapsed = Interlocked.Read(ref now);
        ready.Set();
        return elapsed;
      }));
    try {
      if (!ready.Wait(5000)) throw new Exception("Native listeners did not start.");
      // No intervening /counts requests: old three-minute idle policy would expire.
      Interlocked.Exchange(ref now, lastSlotSeconds * 1000L);
      foreach (var address in new[] { IPAddress.Loopback, IPAddress.IPv6Loopback }) {
        using (var client = new TcpClient(address.AddressFamily)) {
          client.Connect(address, port);
          client.ReceiveTimeout = 2000;
          var stream = client.GetStream();
          byte[] request = Encoding.ASCII.GetBytes("GET /counts HTTP/1.1\r\nHost: localhost\r\n\r\n");
          stream.Write(request, 0, request.Length);
          using (var reader = new StreamReader(stream)) {
            if (!reader.ReadToEnd().Contains("\"tcp\":0,\"udp\":0"))
              throw new Exception("Last-slot counter read failed: " + address);
          }
        }
      }
    } finally {
      File.WriteAllText(stop, "stop");
      if (!task.Wait(5000)) throw new Exception("Native listener did not stop with its fixture.");
    }
  }
}
