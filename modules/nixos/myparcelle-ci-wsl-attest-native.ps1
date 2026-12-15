$ErrorActionPreference = 'Stop'
$stop = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($stopEncoded))
if ($mode -ne 'nat' -and $mode -ne 'mirrored') { throw 'Unknown WSL networking mode.' }
if ($mode -eq 'nat') {
    function Test-PrivateIPv4([string]$address) {
        $parsed = [Net.IPAddress]::Parse($address)
        if ($parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $false }
        $bytes = $parsed.GetAddressBytes()
        return $bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or ($bytes[0] -eq 192 -and $bytes[1] -eq 168)
    }
    if (!(Test-PrivateIPv4 $gateway) -or !(Test-PrivateIPv4 $source4) -or !([Net.IPAddress]::Parse($source6).IsIPv6LinkLocal)) {
        throw 'Canaries accept only private WSL IPv4 and link-local IPv6 addresses.'
    }
    $adapter = @(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $gateway -ErrorAction Stop)
    $wslAliases = @('vEthernet (WSL)', 'vEthernet (WSL (Hyper-V firewall))')
    if ($adapter.Count -ne 1 -or $adapter[0].InterfaceAlias -notin $wslAliases) {
        throw 'The NAT gateway is not on the native WSL virtual switch.'
    }
    $index = $adapter[0].InterfaceIndex
    $virtual = @(Get-NetAdapter -IncludeHidden | Where-Object ifIndex -eq $index)
    if ($virtual.Count -ne 1 -or $virtual[0].HardwareInterface -ne $false -or
        $virtual[0].InterfaceDescription -notlike 'Hyper-V Virtual Ethernet Adapter*') {
        throw 'The WSL gateway is not on a Hyper-V virtual Ethernet adapter.'
    }
    $weakReceive = @(Get-NetIPInterface | Where-Object {
        $_.InterfaceIndex -ne $index -and $_.ConnectionState -eq 'Connected' -and $_.WeakHostReceive -eq 'Enabled'
    })
    if ($weakReceive.Count -ne 0) { throw 'An active non-WSL interface permits weak-host receive.' }
    $link = @(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 | Where-Object IPAddress -like 'fe80:*')
    if ($link.Count -ne 1) { throw 'Expected one native WSL link-local address.' }
    $address4 = $gateway
    $address6 = ($link[0].IPAddress.Split('%')[0] + '%' + $index)
    $peer4 = $source4
    $peer6 = ($source6 + '%' + $index)
} else {
    # Mirrored: the guest shares the loopback of Windows, over IPv4 only (Microsoft
    # excludes IPv6 localhost in mirrored mode). Bind IPv4 loopback only, so no peer
    # needs filtering by address: nothing off this machine can connect.
    $address4 = '127.0.0.1'
    $address6 = ''
    $peer4 = ''
    $peer6 = ''
}
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public static class WslCiCanary {
  public static void Run(string gateway, string link, string source, string source6, int port, string stop, int lifetimeSeconds, Func<long> elapsed = null) {
    if (lifetimeSeconds <= 0) throw new ArgumentOutOfRangeException("lifetimeSeconds");
    var clock = System.Diagnostics.Stopwatch.StartNew();
    if (elapsed == null) elapsed = () => clock.ElapsedMilliseconds;
    var addresses = link.Length == 0 ? new[] { IPAddress.Parse(gateway) } : new[] { IPAddress.Parse(gateway), IPAddress.Parse(link) };
    int count = addresses.Length;
    var peers = source.Length == 0 ? null : new[] { IPAddress.Parse(source), IPAddress.Parse(source6) };
    var names = new[] { "windows4", "windows6" };
    var tcp = new TcpListener[count];
    var udp = new UdpClient[count];
    var tc = new long[count];
    var uc = new long[count];
    var events = count == 2 ? new[] { "", "" } : new[] { "" };
    try {
      for (int i = 0; i < count; i++) {
        var endpoint = new IPEndPoint(addresses[i], port);
        tcp[i] = new TcpListener(endpoint);
        tcp[i].Start(8);
        udp[i] = new UdpClient(endpoint);
      }
      Console.WriteLine("READY:" + addresses[count - 1].ToString().Split('%')[0]);
      long until = elapsed() + lifetimeSeconds * 1000L;
      while (elapsed() < until && !File.Exists(stop)) {
        for (int i = 0; i < count; i++) {
          if (udp[i].Available > 0) {
            var from = new IPEndPoint(i == 0 ? IPAddress.Any : IPAddress.IPv6Any, 0);
            byte[] message = udp[i].Receive(ref from);
            if (SameAddress(from.Address, peers, i) && Encoding.ASCII.GetString(message) == names[i] + "\n") {
              uc[i]++;
              events[i] = names[i] + " UDP from " + from;
              Console.WriteLine(events[i]);
              udp[i].Send(message, message.Length, from);
            }
          }
          if (!tcp[i].Pending()) continue;
          using (var client = tcp[i].AcceptTcpClient()) {
            if (!SameAddress(((IPEndPoint)client.Client.RemoteEndPoint).Address, peers, i)) continue;
            using (var stream = client.GetStream()) {
              client.ReceiveTimeout = 800;
              byte[] request = new byte[1024];
              int length = 0;
              try { length = stream.Read(request, 0, request.Length); } catch (IOException) {}
              string header = Encoding.ASCII.GetString(request, 0, length);
              bool counts = header.StartsWith("GET /counts ");
              if (!counts) {
                tc[i]++;
                events[i] = names[i] + " TCP from " + client.Client.RemoteEndPoint;
                Console.WriteLine(events[i]);
              }
              if (!header.StartsWith("GET ")) continue;
              var eventText = events[i].Replace("\\", "\\\\").Replace("\"", "\\\"");
              string body = counts ? "{\"name\":\"" + names[i] + "\",\"tcp\":" + tc[i] + ",\"udp\":" + uc[i] + ",\"event\":\"" + eventText + "\"}" : names[i];
              var response = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + body);
              try { stream.Write(response, 0, response.Length); } catch (IOException) {}
            }
          }
        }
        Thread.Sleep(30);
      }
      if (!File.Exists(stop)) throw new TimeoutException("Windows canary safety deadline expired.");
    } finally {
      foreach (var listener in tcp) if (listener != null) listener.Stop();
      foreach (var listener in udp) if (listener != null) listener.Close();
    }
  }
  private static bool SameAddress(IPAddress left, IPAddress[] peers, int i) {
    return peers == null || left.Equals(peers[i]);
  }
}
'@
[WslCiCanary]::Run($address4, $address6, $peer4, $peer6, $port, $stop, $lifetime)
