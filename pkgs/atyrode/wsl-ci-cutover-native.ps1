$ErrorActionPreference = 'Stop'
$stop = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($stopEncoded))
$adapter = @(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $gateway -ErrorAction Stop)
if ($adapter.Count -ne 1 -or $adapter[0].InterfaceAlias -notlike 'vEthernet (WSL*') {
    throw 'The NAT gateway is not on the native WSL virtual switch.'
}
$index = $adapter[0].InterfaceIndex
$link = @(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 | Where-Object IPAddress -like 'fe80:*')
if ($link.Count -ne 1) { throw 'Expected one native WSL link-local address.' }
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public static class WslCiCanary {
  public static void Run(string gateway, string link, string source, string source6, int port, string stop) {
    var addresses = new[] { IPAddress.Parse(gateway), IPAddress.Parse(link) };
    var peers = new[] { IPAddress.Parse(source), IPAddress.Parse(source6) };
    var names = new[] { "windows4", "windows6" };
    var tcp = new TcpListener[2];
    var udp = new UdpClient[2];
    var tc = new long[2];
    var uc = new long[2];
    try {
      for (int i = 0; i < 2; i++) {
        var endpoint = new IPEndPoint(addresses[i], port);
        tcp[i] = new TcpListener(endpoint);
        tcp[i].Start(8);
        udp[i] = new UdpClient(endpoint);
      }
      Console.WriteLine("READY:" + addresses[1].ToString().Split('%')[0]);
      var until = DateTime.UtcNow.AddMinutes(14);
      var idleUntil = DateTime.UtcNow.AddMinutes(3);
      while (DateTime.UtcNow < until && DateTime.UtcNow < idleUntil && !File.Exists(stop)) {
        for (int i = 0; i < 2; i++) {
          if (udp[i].Available > 0) {
            var from = new IPEndPoint(i == 0 ? IPAddress.Any : IPAddress.IPv6Any, 0);
            byte[] message = udp[i].Receive(ref from);
            if (SameAddress(from.Address, peers[i]) && Encoding.ASCII.GetString(message) == names[i] + "\n") {
              uc[i]++;
              udp[i].Send(message, message.Length, from);
            }
          }
          if (!tcp[i].Pending()) continue;
          using (var client = tcp[i].AcceptTcpClient()) {
            if (!SameAddress(((IPEndPoint)client.Client.RemoteEndPoint).Address, peers[i])) continue;
            using (var stream = client.GetStream()) {
              client.ReceiveTimeout = 800;
              byte[] request = new byte[1024];
              int length = 0;
              try { length = stream.Read(request, 0, request.Length); } catch (IOException) {}
              string header = Encoding.ASCII.GetString(request, 0, length);
              bool counts = header.StartsWith("GET /counts ");
              if (counts) idleUntil = DateTime.UtcNow.AddMinutes(3);
              if (!counts) tc[i]++;
              if (!header.StartsWith("GET ")) continue;
              string body = counts ? "{\"name\":\"" + names[i] + "\",\"tcp\":" + tc[i] + ",\"udp\":" + uc[i] + "}" : names[i];
              var response = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + body);
              try { stream.Write(response, 0, response.Length); } catch (IOException) {}
            }
          }
        }
        Thread.Sleep(30);
      }
    } finally {
      foreach (var listener in tcp) if (listener != null) listener.Stop();
      foreach (var listener in udp) if (listener != null) listener.Close();
    }
  }
  private static bool SameAddress(IPAddress left, IPAddress right) {
    return left.ToString().Split('%')[0] == right.ToString().Split('%')[0];
  }
}
'@
[WslCiCanary]::Run($gateway, ($link[0].IPAddress.Split('%')[0] + '%' + $index), $source4, $source6, $port, $stop)
