using System;
using System.IO;
using System.Reflection;
using System.Text;

internal static class WindowsOsqueryFixture
{
    private static void Require(bool result, string detail)
    {
        if (!result) throw new Exception(detail);
    }

    private static void Main(string[] args)
    {
        Type helper = Assembly.LoadFrom(args[0]).GetType("Atyrode.Windows.OsqueryFleet", true);
        const BindingFlags privateStatic = BindingFlags.NonPublic | BindingFlags.Static;
        var render = helper.GetMethod("RenderFlags", privateStatic);
        var matches = helper.GetMethod("FlagsMatch", privateStatic);
        var serviceMatches = helper.GetMethod("ServiceMatches", privateStatic);
        const string programFiles = @"D:\Program Files";
        string flags = (string)render.Invoke(null, new object[] { programFiles });
        foreach (string required in new[] {
            @"--enroll_secret_path=D:\Program Files\Atyrode Fleet\osquery-enroll-secret",
            @"--tls_server_certs=D:\Program Files\osquery\certs\certs.pem",
            "--config_plugin=tls", "--logger_plugin=tls", "--distributed_plugin=tls",
            "--disable_distributed=false", "--disable_extensions=true", "--disable_carver=true"
        })
            Require(Array.IndexOf(flags.Split('\n'), required) >= 0, "missing exact flag: " + required);
        Require(flags.EndsWith("\n", StringComparison.Ordinal) && flags.IndexOf('"') < 0 &&
            !flags.Contains("@ProgramFiles@") && !flags.Contains("--enroll_secret_env=") &&
            !flags.Contains("--tls_allow_unsafe"), "unexpected flagfile format or TLS settings");
        string path = args[1];
        File.WriteAllText(path, flags, new UTF8Encoding(false));
        byte[] expected = Encoding.UTF8.GetBytes(flags);
        Require((bool)matches.Invoke(null, new object[] { path, expected }), "the exact flagfile must match");
        File.WriteAllText(path, flags, new UTF8Encoding(true));
        Require(!(bool)matches.Invoke(null, new object[] { path, expected }), "a BOM is flagfile drift");
        File.WriteAllText(path, flags.Replace("--disable_extensions=true", "--disable_extensions=nope"), new UTF8Encoding(false));
        Require(!(bool)matches.Invoke(null, new object[] { path, expected }), "same-length flagfile drift must be detected");

        const string exe = programFiles + @"\osquery\osqueryd\osqueryd.exe";
        const string flagPath = programFiles + @"\osquery\osquery.flags";
        string flagArgument = " --flagfile=\"" + flagPath + "\"";
        string image = "\"" + exe + "\"" + flagArgument;
        Func<string, string, uint, bool> check = (cmd, user, mode) =>
            (bool)serviceMatches.Invoke(null, new object[] { cmd, user, 0x10u, mode, exe, flagPath });
        Require(check(image, "LocalSystem", 2), "the stock MSI service must be recognized");
        Require(!check(exe + flagArgument, "LocalSystem", 2), "an unquoted executable must be refused");
        Require(!check(image + " --config_plugin=filesystem", "LocalSystem", 2), "extra arguments must be refused");
        Require(!check(image, "LocalService", 2), "a foreign service account must be refused");
        Require(!check(image, "LocalSystem", 4), "a disabled service must be left alone");

        var validSecret = helper.GetMethod("ValidSecret", privateStatic);
        Func<string, bool> secret = text => (bool)validSecret.Invoke(null, new object[] { Encoding.UTF8.GetBytes(text) });
        string hex = new string('a', 64);
        Require(secret(hex) && secret(hex + "\n") && secret(new string('F', 32) + new string('0', 32)), "64 hex characters, with an optional newline, are valid");
        Require(!secret(hex.Substring(1)) && !secret(hex + "a") && !secret(hex + "\n\n") && !secret(hex + "\r\n"), "wrong lengths and trailing whitespace must be refused");
        Require(!secret(new string('g', 64)) && !secret(" " + hex.Substring(1)) && !secret(""), "non-hex input must be refused");
    }
}
