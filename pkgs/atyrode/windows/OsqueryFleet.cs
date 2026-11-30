using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using Microsoft.Win32.SafeHandles;

namespace Atyrode.Windows
{
    internal static class OsqueryFleet
    {
        private const string ServiceName = "osqueryd";
        private const string SecretPlacement = "The WSL guest has no readable placed enrollment secret. Run atyrode apply wsl first so it is placed, then apply again from an Administrator terminal.";
        private static readonly TimeSpan ServiceTimeout = TimeSpan.FromSeconds(30);
        private static readonly SecurityIdentifier Admins = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        private static readonly SecurityIdentifier SystemUser = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
        private static readonly SecurityIdentifier Installer = new SecurityIdentifier("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464");

        private sealed class UnsafeState : Exception
        {
            internal UnsafeState(string message) : base(message) { }
        }

        private static int Main(string[] args)
        {
            if (args.Length != 1 || (args[0] != "Plan" && args[0] != "Apply")) return 64;
            try
            {
                using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
                    if (!new WindowsPrincipal(identity).IsInRole(Admins))
                        return Report("inspect", "Open Windows Terminal as Administrator and rerun atyrode windows apply from WSL to verify or configure osquery.");
                return Reconcile(args[0] == "Apply", ReadSecret());
            }
            catch (UnauthorizedAccessException)
            {
                return Report("permission", "Windows denied access to the osquery service or protected paths. Verify the Windows administrator token and ACLs; this does not prove the secret is missing.");
            }
            catch (Win32Exception error)
            {
                if (error.NativeErrorCode == 5)
                    return Report("permission", "Windows denied access to the osquery service or protected paths.");
                return Report("blocked", "A Windows operation on the native osquery service or flagfile failed.");
            }
            catch (InvalidOperationException error)
            {
                var native = error.InnerException as Win32Exception;
                if (native != null && native.NativeErrorCode == 5)
                    return Report("permission", "Windows denied access to control the osquery service.");
                return Report("blocked", "Could not control the native osquery service.");
            }
            catch (UnsafeState error) { return Report("blocked", error.Message); }
            catch (Exception)
            {
                // Never report exception bodies or file contents (an operator-provided
                // flagfile may contain credentials even though ours never does).
                return Report("blocked", "Could not verify or reconcile the native osquery service and flagfile.");
            }
        }

        private static int Report(string status, string detail)
        {
            Console.WriteLine(new JavaScriptSerializer().Serialize(new { status = status, detail = detail }));
            return status == "blocked" || status == "permission" ? 1 : 0;
        }

        private const int SecretLength = 64;

        private static byte[] ReadSecret()
        {
            // The guest pipes the placed secret over stdin; it is never an argument,
            // environment value, temporary file or output. Read one byte past the
            // longest valid input so an oversized stream is refused, not buffered.
            using (Stream input = Console.OpenStandardInput())
            {
                var buffer = new byte[SecretLength + 2];
                int count = 0, read;
                while (count < buffer.Length && (read = input.Read(buffer, count, buffer.Length - count)) > 0)
                    count += read;
                if (count == 0) return null;
                var bytes = new byte[count];
                Array.Copy(buffer, bytes, count);
                Array.Clear(buffer, 0, buffer.Length);
                if (!ValidSecret(bytes))
                    throw new UnsafeState("The guest's placed enrollment secret is not exactly 64 hexadecimal characters; regenerate the fleet-osquery var.");
                return bytes;
            }
        }

        private static bool ValidSecret(byte[] bytes)
        {
            int length = bytes.Length;
            if (length == SecretLength + 1 && bytes[SecretLength] == (byte)'\n') length--;
            if (length != SecretLength) return false;
            for (int i = 0; i < length; i++)
            {
                byte b = bytes[i];
                if (!((b >= (byte)'0' && b <= (byte)'9') || (b >= (byte)'a' && b <= (byte)'f') || (b >= (byte)'A' && b <= (byte)'F')))
                    return false;
            }
            return true;
        }

        private static void RemoveStaleTemporaries(string directory, string name)
        {
            // Only this helper's own pattern: a crash between creating and renaming
            // the temporary file must not leave a stray copy in the protected tree.
            foreach (string stale in Directory.GetFiles(directory, name + ".tmp-*"))
                File.Delete(stale);
        }

        private static int Reconcile(bool apply, byte[] secretBytes)
        {
            string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string root = Path.GetPathRoot(programFiles);
            if (!Environment.Is64BitProcess || root == null || !Regex.IsMatch(root, @"\A[A-Za-z]:\\\z") ||
                new DriveInfo(root).DriveType != DriveType.Fixed ||
                !String.Equals(Path.GetDirectoryName(programFiles), root, StringComparison.OrdinalIgnoreCase) ||
                !InspectPath(root, true, false, true) || !InspectPath(programFiles, true))
                throw new UnsafeState("Program Files is not a protected directory at the root of a local fixed drive.");

            if (secretBytes == null)
                return Report("missing-secret", SecretPlacement);
            string secretDirectory = Path.Combine(programFiles, "Atyrode Fleet");
            string secret = Path.Combine(secretDirectory, "osquery-enroll-secret");
            bool hasDirectory = InspectPath(secretDirectory, true, true);
            bool secretChanged = !hasDirectory || !InspectPath(secret, false, true) || !FlagsMatch(secret, secretBytes);

            string directory = Path.Combine(programFiles, "osquery");
            string binaryDirectory = Path.Combine(directory, "osqueryd");
            string executable = Path.Combine(binaryDirectory, "osqueryd.exe");
            string certDirectory = Path.Combine(directory, "certs");
            string certs = Path.Combine(certDirectory, "certs.pem");
            string flags = Path.Combine(directory, "osquery.flags");
            bool directoryExists = InspectPath(directory, true);
            bool installed = directoryExists && InspectPath(binaryDirectory, true) && InspectPath(executable, false);
            bool hasCerts = directoryExists && InspectPath(certDirectory, true) && InspectPath(certs, false);
            bool hasFlags = directoryExists && InspectPath(flags, false);
            VerifyService(executable, flags, installed);
            if (!installed)
            {
                if (directoryExists)
                    throw new UnsafeState("The reserved osquery directory exists without the MSI service. Inspect the leftover installation before installing osquery.");
                return Report("missing", "The WinGet osquery MSI service is not installed.");
            }
            if (!hasCerts)
                throw new UnsafeState("The osquery MSI TLS bundle is missing. Repair the native osquery package first.");

            byte[] wanted = Encoding.UTF8.GetBytes(RenderFlags(programFiles));
            bool flagsChanged = !hasFlags || !FlagsMatch(flags, wanted);
            bool changed = flagsChanged || secretChanged;
            if (apply)
            {
                if (hasDirectory) RemoveStaleTemporaries(secretDirectory, "osquery-enroll-secret");
                if (directoryExists) RemoveStaleTemporaries(directory, "osquery.flags");
            }
            using (var service = new ServiceController(ServiceName))
            {
                ServiceControllerStatus status = service.Status;
                // The MSI starts osqueryd asynchronously (ServiceControl Wait=no).
                // Let that transition settle before deciding whether to stop it.
                if (status == ServiceControllerStatus.StartPending || status == ServiceControllerStatus.StopPending)
                {
                    if (!apply) return Report("change", "The osquery service is transitioning; inspect the settled service before reconciling.");
                    service.WaitForStatus(status == ServiceControllerStatus.StartPending
                        ? ServiceControllerStatus.Running : ServiceControllerStatus.Stopped, ServiceTimeout);
                    status = service.Status;
                }
                if (status != ServiceControllerStatus.Running && status != ServiceControllerStatus.Stopped)
                    throw new UnsafeState("The osquery service is not running or stopped. Inspect it before retrying.");
                if (!changed && status == ServiceControllerStatus.Running)
                    return Report("configured", "The Fleet flagfile and enrollment secret match and the native service is running (server enrollment not probed).");
                if (!apply)
                    return Report("change", changed ? "Reconcile the Fleet enrollment secret and flagfile and restart the osquery service." : "Start the stopped osquery service with its matching Fleet flagfile.");

                // Stop before replacing the file so a failed start leaves a stopped
                // service, never a running service using the previous configuration.
                if (changed)
                {
                    if (status == ServiceControllerStatus.Running)
                    {
                        if (service.DependentServices.Length != 0)
                            throw new UnsafeState("The osquery service has dependents. It was not stopped.");
                        service.Stop();
                        service.WaitForStatus(ServiceControllerStatus.Stopped, ServiceTimeout);
                    }
                    if (secretChanged)
                    {
                        if (!hasDirectory)
                        {
                            var directoryAcl = new DirectorySecurity();
                            directoryAcl.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)");
                            Directory.CreateDirectory(secretDirectory, directoryAcl);
                        }
                        ReplaceProtectedFile(secret, secretBytes, File.Exists(secret));
                    }
                    if (flagsChanged) ReplaceProtectedFile(flags, wanted, hasFlags);
                }
                service.Start();
                service.WaitForStatus(ServiceControllerStatus.Running, ServiceTimeout);
            }
            return Report("configured", "The Fleet flagfile and enrollment secret match and the native service is running (server enrollment not probed).");
        }

        private static string RenderFlags(string programFiles)
        {
            using (var reader = new StreamReader(typeof(OsqueryFleet).Assembly.GetManifestResourceStream("FleetFlags")))
                // gflags reads one flag per line. Spaces in the value are literal;
                // shell quoting would instead become part of the filename.
                return reader.ReadToEnd().Replace("@ProgramFiles@", programFiles);
        }

        private static bool FlagsMatch(string path, byte[] wanted)
        {
            // Insist on the exact bytes: a BOM, for example, can prevent gflags
            // from recognizing the first line even though StreamReader strips it.
            using (var file = File.OpenRead(path))
            {
                if (file.Length != wanted.Length) return false;
                foreach (byte b in wanted)
                    if (file.ReadByte() != b) return false;
                return true;
            }
        }

        private static void ReplaceProtectedFile(string path, byte[] bytes, bool exists)
        {
            string temporary = path + ".tmp-" + Path.GetRandomFileName();
            var acl = new FileSecurity();
            acl.SetSecurityDescriptorSddlForm("O:BAD:P(A;;FA;;;BA)(A;;FA;;;SY)");
            bool created = false;
            try
            {
                using (var file = new FileStream(temporary, FileMode.CreateNew, FileSystemRights.Write, FileShare.None,
                    4096, FileOptions.None, acl))
                {
                    created = true;
                    file.Write(bytes, 0, bytes.Length);
                    file.Flush(true);
                }
                if (exists) File.Replace(temporary, path, null);
                else File.Move(temporary, path);
            }
            finally { if (created) File.Delete(temporary); }
        }

        private static bool Trusted(SecurityIdentifier sid)
        {
            return Admins.Equals(sid) || SystemUser.Equals(sid) || Installer.Equals(sid);
        }

        private static bool InspectPath(string path, bool directory, bool secret = false, bool root = false)
        {
            FileAttributes attributes;
            try { attributes = File.GetAttributes(path); }
            catch (FileNotFoundException) { return false; }
            catch (DirectoryNotFoundException) { return false; }
            if ((attributes & FileAttributes.ReparsePoint) != 0 ||
                ((attributes & FileAttributes.Directory) != 0) != directory)
                throw new UnsafeState("Unexpected file type or reparse point at the reserved osquery path: " + path);

            const AccessControlSections sections = AccessControlSections.Owner | AccessControlSections.Access;
            FileSystemSecurity security = directory
                ? (FileSystemSecurity)Directory.GetAccessControl(path, sections) : File.GetAccessControl(path, sections);
            var raw = new RawSecurityDescriptor(security.GetSecurityDescriptorBinaryForm(), 0);
            var acl = raw.DiscretionaryAcl;
            if (secret)
            {
                if ((!Admins.Equals(raw.Owner) && !SystemUser.Equals(raw.Owner)) || acl == null || acl.Count != 2 ||
                    (directory && (raw.ControlFlags & ControlFlags.DiscretionaryAclProtected) == 0))
                    throw new UnsafeState("The enrollment path is not protected for Administrators and SYSTEM: " + path);
                bool admins = false, system = false;
                foreach (GenericAce entry in acl)
                {
                    var rule = entry as CommonAce;
                    var flags = directory ? AceFlags.ContainerInherit | AceFlags.ObjectInherit : AceFlags.None;
                    if (rule == null || rule.IsCallback || rule.AceQualifier != AceQualifier.AccessAllowed ||
                        rule.AccessMask != (int)FileSystemRights.FullControl || (rule.AceFlags & ~AceFlags.Inherited) != flags)
                        throw new UnsafeState("Unexpected access rules at the reserved enrollment path: " + path);
                    admins |= Admins.Equals(rule.SecurityIdentifier);
                    system |= SystemUser.Equals(rule.SecurityIdentifier);
                }
                if (!admins || !system)
                    throw new UnsafeState("Unexpected owner permissions at the reserved enrollment path: " + path);
            }
            else
            {
                const int genericWrite = 0x40000000;
                int writes = (int)(FileSystemRights.DeleteSubdirectoriesAndFiles |
                    FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership);
                // Stock Windows permits users to create their own folders at the
                // volume root, but not to delete or replace Program Files itself.
                if (!root) writes |= genericWrite | (int)(FileSystemRights.Write | FileSystemRights.Delete);
                AssertTrustedAcl(raw, writes, "the reserved osquery path: " + path);
            }
            return true;
        }

        private static void AssertTrustedAcl(RawSecurityDescriptor security, int writes, string resource)
        {
            const int genericAll = 0x10000000;
            if (!Trusted(security.Owner) || security.DiscretionaryAcl == null)
                throw new UnsafeState("Untrusted owner or missing ACL for " + resource);
            foreach (GenericAce entry in security.DiscretionaryAcl)
            {
                if ((entry.AceFlags & AceFlags.InheritOnly) != 0) continue;
                var rule = entry as QualifiedAce;
                if (rule == null || (rule.AceQualifier == AceQualifier.AccessAllowed &&
                    !Trusted(rule.SecurityIdentifier) && (rule.AccessMask & (genericAll | writes)) != 0))
                    throw new UnsafeState("Untrusted write access to " + resource);
            }
        }

        private static void VerifyService(string executable, string flags, bool installed)
        {
            const uint scManagerConnect = 1, serviceQueryConfig = 1, readControl = 0x20000;
            const int serviceDoesNotExist = 1060;
            using (var manager = OpenSCManagerW(null, null, scManagerConnect))
            {
                if (manager.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                using (var service = OpenServiceW(manager, ServiceName, serviceQueryConfig | readControl))
                {
                    if (service.IsInvalid)
                    {
                        int error = Marshal.GetLastWin32Error();
                        if (error != serviceDoesNotExist) throw new Win32Exception(error);
                        if (installed) throw new UnsafeState("The native osquery binary exists but its MSI service is missing. Repair the package first.");
                        return;
                    }
                    // Both queries document an 8 KiB upper bound.
                    const int size = 8192;
                    IntPtr config = Marshal.AllocHGlobal(size);
                    try
                    {
                        uint ignored;
                        if (!QueryServiceConfigW(service, config, size, out ignored))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                        var data = Marshal.PtrToStructure<ServiceConfig>(config);
                        if (!installed || !ServiceMatches(Marshal.PtrToStringUni(data.BinaryPathName),
                            Marshal.PtrToStringUni(data.ServiceStartName), data.ServiceType, data.StartType, executable, flags))
                            throw new UnsafeState("The reserved osqueryd service has a foreign command, account, or start mode. It was not modified.");
                    }
                    finally { Marshal.FreeHGlobal(config); }
                    var security = new byte[size];
                    uint needed;
                    const uint ownerAndDacl = 0x5;
                    if (!QueryServiceObjectSecurity(service, ownerAndDacl, security, size, out needed))
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    const int writes = 0x40000000 | 0xD0000 | 0x2; // GENERIC_WRITE, DELETE/WRITE_DAC/WRITE_OWNER, SERVICE_CHANGE_CONFIG
                    AssertTrustedAcl(new RawSecurityDescriptor(security, 0), writes, "the reserved osqueryd service");
                }
            }
        }

        private static bool ServiceMatches(string image, string account, uint serviceType, uint startMode, string executable, string flags)
        {
            // Require the MSI's exact arguments and a quoted binary path when it
            // contains whitespace. Do not accept extra service arguments.
            string args = " --flagfile=\"" + flags + "\"";
            return (String.Equals(image, "\"" + executable + "\"" + args, StringComparison.OrdinalIgnoreCase) ||
                (executable.IndexOfAny(new[] { ' ', '\t' }) < 0 && String.Equals(image, executable + args, StringComparison.OrdinalIgnoreCase))) &&
                (String.Equals(account, "LocalSystem", StringComparison.OrdinalIgnoreCase) ||
                    String.Equals(account, @"NT AUTHORITY\SYSTEM", StringComparison.OrdinalIgnoreCase)) &&
                serviceType == 0x10 && startMode == 2; // SERVICE_WIN32_OWN_PROCESS, SERVICE_AUTO_START
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ServiceConfig
        {
            internal uint ServiceType, StartType, ErrorControl;
            internal IntPtr BinaryPathName, LoadOrderGroup;
            internal uint TagId;
            internal IntPtr Dependencies, ServiceStartName, DisplayName;
        }

        private sealed class ServiceHandle : SafeHandleZeroOrMinusOneIsInvalid
        {
            private ServiceHandle() : base(true) { }
            protected override bool ReleaseHandle() { return CloseServiceHandle(handle); }
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern ServiceHandle OpenSCManagerW(string machine, string database, uint access);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern ServiceHandle OpenServiceW(ServiceHandle manager, string name, uint access);

        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool QueryServiceConfigW(ServiceHandle service, IntPtr config, uint size, out uint needed);

        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool QueryServiceObjectSecurity(ServiceHandle service, uint sections, [Out] byte[] security, uint size, out uint needed);

        [DllImport("advapi32.dll", ExactSpelling = true)]
        private static extern bool CloseServiceHandle(IntPtr service);
    }
}
