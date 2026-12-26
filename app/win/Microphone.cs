using System;
using System.IO;
using System.Text;
using System.Net.Security;
using System.Net.Sockets;
using System.Threading;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace LanKvm
{
    // Only the installed VB-CABLE pair can be targeted. Never fall back to speakers.
    internal sealed class Cable : IDisposable
    {
        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] private class Devices {}
        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDevices {
            void EnumEndpoints(int flow, int flags, out IntPtr collection);
            void GetDefaultAudioEndpoint(int flow, int role, out IEndpoint endpoint);
            void GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IEndpoint endpoint);
        }
        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IEndpoint {
            void Activate(ref Guid iid, uint context, IntPtr options, [MarshalAs(UnmanagedType.IUnknown)] out object result);
            void OpenPropertyStore();
            void GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
            void GetState(out uint state);
        }
        [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] private class Policy {}
        [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPolicy {
            void GetMixFormat(); void GetDeviceFormat(); void ResetDeviceFormat(); void SetDeviceFormat();
            void GetProcessingPeriod(); void SetProcessingPeriod(); void GetShareMode(); void SetShareMode();
            void GetPropertyValue(); void SetPropertyValue();
            void SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
            void SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string id, int enabled);
        }
        private readonly IDevices devices = (IDevices)new Devices();
        private readonly IPolicy policy = (IPolicy)new Policy();
        private const string Journal = @"Software\LanKvm\TemporaryAudio";
        internal static string Find(int flow)
        {
            string sub = flow == 0 ? "Render" : "Capture";
            string name = flow == 0 ? "CABLE Input" : "CABLE Output";
            using (RegistryKey root = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64))
            using (RegistryKey list = root.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\" + sub))
            {
                foreach (string key in list.GetSubKeyNames())
                using (RegistryKey entry = list.OpenSubKey(key))
                using (RegistryKey values = entry.OpenSubKey("Properties"))
                {
                    if (values == null || ((int)entry.GetValue("DeviceState", 4) & 12) != 0) continue;
                    if ((string)values.GetValue("{a45c254e-df1c-4efd-8020-67d146a850e0},2") != name ||
                        (string)values.GetValue("{b3f8fa53-0004-438e-9003-51a46e139bfc},6") != "VB-Audio Virtual Cable") continue;
                    return "{0.0." + flow + ".00000000}." + key;
                }
            }
            throw new IOException("找不到 VB-CABLE 的 " + name);
        }
        internal string Default(int flow, int role)
        {
            try {
                IEndpoint endpoint;
                devices.GetDefaultAudioEndpoint(flow, role, out endpoint);
                try { string id; endpoint.GetId(out id); return id; }
                finally { Marshal.ReleaseComObject(endpoint); }
            } catch (COMException) { return ""; }
        }
        internal uint State(string id)
        {
            IEndpoint endpoint;
            devices.GetDevice(id, out endpoint);
            try { uint state; endpoint.GetState(out state); return state; }
            finally { Marshal.ReleaseComObject(endpoint); }
        }
        // Observe recording sessions on CABLE Output, never the player on CABLE Input.
        // Opening a recording stream here would make LanKvm wake itself.
        [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessions {
            void GetAudioSessionControl(); void GetSimpleAudioVolume();
            void GetSessionEnumerator(out ISessionList sessions);
        }
        [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessionList {
            void GetCount(out int count);
            void GetSession(int index, out ISession session);
        }
        [ComImport, Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISession {
            void GetState(out int state);
        }
        private ISessions recording;
        internal bool Recording() {
            if (recording == null) {
                IEndpoint endpoint;
                devices.GetDevice(Find(1), out endpoint);
                try {
                    object manager;
                    Guid id = typeof(ISessions).GUID;
                    endpoint.Activate(ref id, 23, IntPtr.Zero, out manager);
                    recording = (ISessions)manager;
                } finally { Marshal.ReleaseComObject(endpoint); }
            }
            ISessionList list;
            recording.GetSessionEnumerator(out list);
            try {
                int count;
                list.GetCount(out count);
                for (int i = 0; i < count; ++i) {
                    ISession session;
                    list.GetSession(i, out session);
                    try {
                        int state;
                        session.GetState(out state);
                        if (state == 1) return true; // AudioSessionStateActive
                    } finally { Marshal.ReleaseComObject(session); }
                }
                return false;
            } finally { Marshal.ReleaseComObject(list); }
        }
        private static bool Same(string a, string b) { return String.Equals(a,b,StringComparison.OrdinalIgnoreCase); }
        private void Enable(string id)
        {
            if (State(id) == 2) policy.SetEndpointVisibility(id, 1);
            for (int attempt = 0; attempt < 20; ++attempt) {
                if (State(id) == 1) return;
                Thread.Sleep(50);
            }
            throw new IOException("请在声音面板启用 CABLE Input 和 CABLE Output");
        }
        internal void Start()
        {
            string output = Find(0), input = Find(1);
            using (RegistryKey saved = Registry.CurrentUser.CreateSubKey(Journal))
            {
                // Enabling an endpoint can cause Windows to select it for playback.
                // Capture defaults before touching either side and preserve speakers.
                for (int f = 0; f < 2; ++f)
                for (int r = 0; r < 3; ++r)
                    saved.SetValue("old" + f + r, Default(f,r));
                saved.SetValue("our0", output);
                saved.SetValue("our1", input);
                Enable(output);
                Enable(input);
                for (int r = 0; r < 3; ++r) {
                    RestoreRole(saved, 0, r);
                    if (!Same(Default(1,r), input)) policy.SetDefaultEndpoint(input,r);
                }
            }
        }
        private void RestoreRole(RegistryKey saved, int f, int r)
        {
            string old = saved.GetValue("old"+f+r) as string;
            string ours = saved.GetValue("our"+f) as string;
            if (!String.IsNullOrEmpty(old) && !String.IsNullOrEmpty(ours) && !Same(old,ours)
                && Same(Default(f,r),ours) && State(old) == 1) policy.SetDefaultEndpoint(old,r);
        }
        internal void Restore()
        {
            using (RegistryKey saved = Registry.CurrentUser.OpenSubKey(Journal)) {
                if (saved == null) return;
                for (int f = 0; f < 2; ++f)
                for (int r = 0; r < 3; ++r)
                    try { RestoreRole(saved, f, r); } catch (COMException) { }
            }
            Registry.CurrentUser.DeleteSubKey(Journal, false);
        }
        public void Dispose()
        {
            try { Restore(); } catch (Exception e) { Console.Error.WriteLine(e.Message); }
            if (recording != null) Marshal.ReleaseComObject(recording);
            Marshal.ReleaseComObject(devices);
            Marshal.ReleaseComObject(policy);
        }
    }

    internal static class MicIdentity
    {
        internal static X509Certificate2 Load()
        {
            string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "LanKvm");
            Directory.CreateDirectory(root);
            string path = Path.Combine(root,"microphone.identity");
            if (!File.Exists(path)) {
                using (RSA rsa = RSA.Create()) {
                    rsa.KeySize = 2048;
                    CertificateRequest req = new CertificateRequest("CN=LanKvm", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
                    req.CertificateExtensions.Add(new X509BasicConstraintsExtension(false,false,0,true));
                    req.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature | X509KeyUsageFlags.KeyEncipherment,true));
                    using (X509Certificate2 cert = req.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1),DateTimeOffset.UtcNow.AddYears(5))) {
                        byte[] blob = ProtectedData.Protect(cert.Export(X509ContentType.Pfx), null, DataProtectionScope.CurrentUser);
                        using (var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None)) file.Write(blob,0,blob.Length);
                    }
                }
            }
            return new X509Certificate2(ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser),
                (string)null, X509KeyStorageFlags.UserKeySet);
        }
        internal static string Fingerprint(X509Certificate2 cert)
        {
            using (var hash = SHA256.Create()) return BitConverter.ToString(hash.ComputeHash(cert.RawData)).Replace("-","");
        }
    }

    internal sealed class MicPlayer : IDisposable
    {
        [StructLayout(LayoutKind.Sequential,Pack=2)]
        private struct Pcm {
            public ushort format,channels;
            public uint rate,bytesPerSecond;
            public ushort align,bits,extra;
        }
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        private struct Caps {
            public ushort mid,pid;
            public uint version;
            [MarshalAs(UnmanagedType.ByValTStr,SizeConst=32)] public string name;
            public uint formats;
            public ushort channels,reserved;
            public uint support;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct Header {
            public IntPtr data;
            public uint length,recorded;
            public IntPtr user;
            public uint flags,loops;
            public IntPtr next,reserved;
        }
        [DllImport("winmm.dll")] static extern uint waveOutGetNumDevs();
        [DllImport("winmm.dll",CharSet=CharSet.Unicode)] static extern uint waveOutGetDevCapsW(UIntPtr id,out Caps caps,int n);
        [DllImport("winmm.dll")] static extern uint waveOutOpen(out IntPtr h,uint id,ref Pcm format,IntPtr fn,IntPtr user,uint flags);
        [DllImport("winmm.dll")] static extern uint waveOutPrepareHeader(IntPtr h,IntPtr p,int size);
        [DllImport("winmm.dll")] static extern uint waveOutWrite(IntPtr h,IntPtr p,int size);
        [DllImport("winmm.dll")] static extern uint waveOutUnprepareHeader(IntPtr h,IntPtr p,int size);
        [DllImport("winmm.dll")] static extern uint waveOutReset(IntPtr h);
        [DllImport("winmm.dll")] static extern uint waveOutClose(IntPtr h);
        private IntPtr handle;
        private readonly IntPtr[] buffers = new IntPtr[6];
        private static readonly int size = Marshal.SizeOf(typeof(Header));
        private static readonly int flagOffset = Marshal.OffsetOf(typeof(Header),"flags").ToInt32();
        internal const int Bytes = 640; // 20 ms, mono signed PCM16 LE at 16 kHz.
        private static void Check(uint code) {
            if (code != 0) throw new IOException("VB-CABLE 播放错误 " + code);
        }
        public MicPlayer()
        {
            Pcm format = new Pcm {format=1,channels=1,rate=16000,bytesPerSecond=32000,align=2,bits=16};
            for (int attempt=0; attempt<15 && handle==IntPtr.Zero; ++attempt) {
                for(uint id=0; id<waveOutGetNumDevs(); ++id) {
                    Caps caps;
                    if(waveOutGetDevCapsW((UIntPtr)id,out caps,Marshal.SizeOf(typeof(Caps)))!=0 ||
                        !caps.name.StartsWith("CABLE Input (VB-Audio",StringComparison.OrdinalIgnoreCase)) continue;
                    Check(waveOutOpen(out handle,id,ref format,IntPtr.Zero,IntPtr.Zero,0));
                    break;
                }
                if(handle == IntPtr.Zero) Thread.Sleep(80);
            }
            if(handle == IntPtr.Zero) throw new IOException("没有可用的 CABLE Input");
            try {
                for(int i=0; i<buffers.Length; i++) {
                    IntPtr p=buffers[i]=Marshal.AllocHGlobal(size+Bytes);
                    Marshal.StructureToPtr(new Header{data=IntPtr.Add(p,size),length=Bytes},p,false);
                    Check(waveOutPrepareHeader(handle,p,size));
                }
            } catch { Dispose(); throw; }
        }
        public bool Write(byte[] frame)
        {
            foreach(IntPtr p in buffers) {
                if ((Marshal.ReadInt32(p,flagOffset) & 16)!=0) continue; // WHDR_INQUEUE
                Marshal.Copy(frame,0,IntPtr.Add(p,size),Bytes);
                Check(waveOutWrite(handle,p,size));
                return true;
            }
            return false;
        }
        public void Clear() { Check(waveOutReset(handle)); }
        public void Dispose() {
            if(handle==IntPtr.Zero) return;
            waveOutReset(handle);
            foreach(IntPtr p in buffers) if(p!=IntPtr.Zero) {
                if(waveOutUnprepareHeader(handle,p,size)==0) Marshal.FreeHGlobal(p);
            }
            waveOutClose(handle);
            handle=IntPtr.Zero;
        }
    }

    // Only inspect the accessible control under the pointer in Guangying.
    // MSAA calls can block in an unresponsive renderer. Keep them off the audio
    // and keyboard threads, expire stale results and never invoke the control.
    internal sealed class VoiceButtonHover : IDisposable {
        const string Product = "光影图像 X AI无限画布";
        const int Button = 43, Unavailable = 1, Expanded = 512, Hidden = 32768, Offscreen = 65536;
        [StructLayout(LayoutKind.Sequential)]
        internal struct Point { public int X, Y; }
        [DllImport("user32.dll")] static extern bool GetCursorPos(out Point p);
        [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point p);
        [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr w, uint flag);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, out int pid);
        [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr w,StringBuilder name,int size);
        [DllImport("user32.dll")] static extern bool IsChild(IntPtr parent,IntPtr child);
        [DllImport("oleacc.dll")] static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint obj, ref Guid iid,
            [MarshalAs(UnmanagedType.Interface)]out Accessibility.IAccessible node);
        delegate bool ChildProc(IntPtr hwnd, IntPtr param);
        [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr w,ChildProc cb,IntPtr param);

        private IntPtr window, renderer;
        private int process;
        private bool target;
        private volatile bool closed, enabled;
        private volatile int lastMatch;
        private volatile bool hit;
        private Thread worker;
        private readonly StringBuilder name = new StringBuilder(128);

        internal bool Check(bool allow) {
            if(!allow)hit=false;
            enabled=allow;
            if(allow && worker==null){
                worker=new Thread(Watch){ IsBackground=true, Name="LanKvm voice button" };
                worker.SetApartmentState(ApartmentState.STA);
                worker.Start();
            }
            return allow && hit && unchecked((uint)(Environment.TickCount-lastMatch))<350;
        }
        private void Watch() {
            Point previous=new Point();
            bool baseline=false;
            int lastMove=0;
            while(!closed) {
                try {
                    Point pos;
                    if(!enabled || !GetCursorPos(out pos)){
                        hit=false;
                        baseline=false;
                        window=IntPtr.Zero;
                        Thread.Sleep(100);
                        continue;
                    }
                    bool moved=baseline && (pos.X!=previous.X || pos.Y!=previous.Y);
                    if(!baseline)lastMove=unchecked(Environment.TickCount-12000);
                    if(moved)lastMove=Environment.TickCount;
                    previous=pos;
                    baseline=true;
                    bool candidate=unchecked((uint)(Environment.TickCount-lastMove))<11000 && IsApp(pos);
                    bool match=candidate && IsVoiceButton(pos);
                    if(match) {
                        Point actual;
                        match=GetCursorPos(out actual) && actual.X==pos.X && actual.Y==pos.Y &&
                              GetAncestor(WindowFromPoint(actual),2)==window;
                    }
                    if(match)lastMatch=Environment.TickCount;
                    hit=match && enabled;
                    Thread.Sleep(candidate ? (moved ? 22 : 82) : 34);
                } catch(Exception) { hit=false; Thread.Sleep(120); }
            }
        }
        private bool IsApp(Point pos) {
            IntPtr current=GetAncestor(WindowFromPoint(pos),2);
            int pid;
            if(current==IntPtr.Zero || GetWindowThreadProcessId(current,out pid)==0)return false;
            if(current==window && process==pid && (!target || IsChild(current,renderer)))return target;
            window=current; process=pid; target=false;
            GetClassName(current,name,name.Capacity);
            if(name.ToString()!="Chrome_WidgetWin_1")return false;
            using(var app=System.Diagnostics.Process.GetProcessById(pid)){
                if(!String.Equals(app.ProcessName,Product,StringComparison.OrdinalIgnoreCase))return false;
                var file=app.MainModule;
                if(!String.Equals(file.ModuleName,Product+".exe",StringComparison.OrdinalIgnoreCase) ||
                    file.FileVersionInfo.ProductName!=Product)return false;
            }
            renderer=IntPtr.Zero;
            // Electron lazily publishes its accessibility tree.
            EnumChildWindows(current,delegate(IntPtr w, IntPtr ignored){
                GetClassName(w,name,name.Capacity);
                if(name.ToString()=="Chrome_RenderWidgetHostHWND") {
                    renderer=w;
                    var iid=typeof(Accessibility.IAccessible).GUID;
                    Accessibility.IAccessible root;
                    if(AccessibleObjectFromWindow(w,0xfffffffc,ref iid,out root)==0 && root!=null)
                        Marshal.ReleaseComObject(root);
                }
                return true;
            },IntPtr.Zero);
            target=true;
            return renderer!=IntPtr.Zero;
        }
        private bool IsVoiceButton(Point pos) {
            Accessibility.IAccessible node;
            object child;
            if(renderer==IntPtr.Zero)return false;
            var iid=typeof(Accessibility.IAccessible).GUID;
            if(AccessibleObjectFromWindow(renderer,0xfffffffc,ref iid,out node)!=0 || node==null)return false;
            child=0;
            try {
                for(int level=0;level<12;level++){
                    var found=node.accHitTest(pos.X,pos.Y);
                    var next=found as Accessibility.IAccessible;
                    if(next==null && level==0 && node.accChildCount==1)next=node.get_accChild(1) as Accessibility.IAccessible;
                    if(next==null){
                        if(found is int)child=found;
                        break;
                    }
                    bool same=Object.ReferenceEquals(node,next);
                    Marshal.ReleaseComObject(node);
                    node=next;
                    if(same)break;
                }
                // Chromium initially exposes a placeholder document (role 15).
                // Query its state even before it reports a button. This requests
                // the renderer's accessibility tree for the following hit test.
                int state=Convert.ToInt32(node.get_accState(child));
                for(int depth=0;depth<5 && node!=null;depth++) {
                    if(Convert.ToInt32(node.get_accRole(child))==Button) {
                        if(node.get_accName(child)!="语音输入")return false;
                        if(depth!=0)state=Convert.ToInt32(node.get_accState(child));
                        if((state & (Unavailable|Expanded|Hidden|Offscreen))!=0)return false;
                        int x,y,w,h;
                        node.accLocation(out x,out y,out w,out h,child);
                        return w>0 && h>0 && pos.X>=x && pos.X<x+w && pos.Y>=y && pos.Y<y+h;
                    }
                    if(Convert.ToInt32(child)==0) {
                        var parent=node.accParent as Accessibility.IAccessible;
                        Marshal.ReleaseComObject(node);
                        node=parent;
                    }
                    child=0;
                }
                return false;
            } finally { if(node!=null)Marshal.ReleaseComObject(node); }
        }
        public void Dispose(){ closed=true; enabled=false; }
    }

    internal sealed class MicReceiver
    {
        private const string SettingsKey = @"Software\LanKvm";
        private const string BlockMic = "BlockMicrophone";
        private readonly X509Certificate2 identity;
        public readonly string Fingerprint;
        private readonly object gate = new object();
        private TcpClient active;
        private bool stopped;
        private bool blocked;
        private readonly ManualResetEvent idle = new ManualResetEvent(true);
        private volatile string info = "等待 Mac 开启";
        public volatile int Peak;
        public long Dropped;
        public string Info { get { return info; } }
        public bool Blocked { get { lock(gate) return blocked; } }
        public bool SetBlocked(bool value) {
            lock(gate) {
                // The receiver's local opt-out must survive a restart, even when
                // the paired Mac has automatic resume enabled.
                bool saved = true;
                try {
                    using (var key = Registry.CurrentUser.CreateSubKey(SettingsKey))
                        key.SetValue(BlockMic, value ? 1 : 0, RegistryValueKind.DWord);
                } catch (Exception) {
                    saved = false;
                    value = true;
                }
                blocked=value;
                if(value && active!=null) active.Close();
                info=value ? "已在本机停用" : "等待 Mac 开启";
                return saved;
            }
        }
        internal MicReceiver() {
            Fingerprint="";
            try {
                using (var key = Registry.CurrentUser.OpenSubKey(SettingsKey))
                    blocked = key != null && !Object.Equals(key.GetValue(BlockMic, 0), 0);
            } catch (Exception) { blocked = true; }
            if (blocked) info = "已在本机停用";
            try {
                identity=MicIdentity.Load();
                Fingerprint=MicIdentity.Fingerprint(identity);
                using (new Cable()) {} // Restore the previous input after an unclean exit.
            } catch(Exception e) {info="话筒不可用 "+e.Message;}
        }
        public void Stop() {
            lock(gate) {
                stopped=true;
                if(active!=null) active.Close();
            }
            idle.WaitOne(1500);
        }
        private static bool Authorized(SslStream ssl,string token,out int version) {
            version=1;
            byte[] expected=Encoding.UTF8.GetBytes("LKM1 "+token+"\n");
            if(expected.Length>1024 || String.IsNullOrEmpty(token))return false;
            byte[] bytes=new byte[expected.Length];
            ReadFull(ssl,bytes);
            version=bytes[3]=='3' ? 3 : bytes[3]=='2' ? 2 : 1;
            expected[3]=(byte)('0'+version);
            int mismatch=0;
            for(int i=0;i<bytes.Length;i++)mismatch |= bytes[i]^expected[i];
            return mismatch==0;
        }
        private static void ReadFull(Stream s,byte[] data) {
            int n=0;
            while(n<data.Length){
                int count=s.Read(data,n,data.Length-n);
                if(count==0)throw new EndOfStreamException();
                n+=count;
            }
        }
        internal void Receive(TcpClient client, NetworkStream stream,string token)
        {
            if(identity==null)return;
            client.ReceiveTimeout=5000;client.SendTimeout=3000;
            using(var tls=new SslStream(stream,false)){
                tls.AuthenticateAsServer(identity,false,SslProtocols.Tls12,false);
                int version;
                if(!Authorized(tls,token,out version)){ tls.WriteByte(0x11);return; }
                bool v2=version>=2;
                lock(gate){
                    if(stopped || blocked || active!=null){tls.WriteByte(0x12);return;}
                    active=client;
                    idle.Reset();
                }
                try{
                    info="正在连接 VB-CABLE";
                    using(var cable=new Cable()){
                        cable.Start();
                        using(var hover=new VoiceButtonHover())
                        using(var player=new MicPlayer()){
                            tls.WriteByte((byte)(5+version));
                            client.ReceiveTimeout=v2 ? 5000 : 2600;
                            byte[] pcm=new byte[MicPlayer.Bytes];
                            int last=-1;
                            int ack=0, previousFlags=-1;
                            bool playing=false;
                            var clock=System.Diagnostics.Stopwatch.StartNew();
                            long nextPoll=0;
                            int demand=0;
                            while(true) {
                                // V2 separates the selected route, a PCM payload, and the
                                // capture state. Idle packets are one-byte heartbeats.
                                int header=tls.ReadByte();
                                if(header<0)break;
                                // Only v3 opts into the local hit test. A hover hint
                                // never counts as a recording session for playback.
                                bool hoverPermitted=version>=3 && (header&128)!=0;
                                if(version>=3)header&=127;
                                if(header>(v2 ? 79 : 3))break;
                                int route=header & 3;
                                bool hasAudio=v2 ? (header&4)!=0 : (route&2)!=0;
                                bool automatic=(header&8)!=0;
                                int phase=header>>4;
                                if(hasAudio && (route&2)==0) break;
                                if(!automatic || (route&2)==0){
                                    demand=0;
                                    nextPoll=0;
                                } else if(clock.ElapsedMilliseconds>=nextPoll){
                                    demand=cable.Recording() ? 1 : 0;
                                    nextPoll=clock.ElapsedMilliseconds+(demand==0 ? 12 : 45);
                                }
                                int peak=0;
                                if(hasAudio){
                                    ReadFull(tls,pcm);
                                    if(!automatic || demand!=0){
                                        if(!player.Write(pcm))Interlocked.Increment(ref Dropped);
                                        playing=true;
                                        for(int j=0;j<pcm.Length;j+=2)
                                            peak=Math.Max(peak,Math.Abs((int)BitConverter.ToInt16(pcm,j)));
                                    }
                                }
                                if(playing && ((route&2)==0 || (automatic && demand==0))){
                                    player.Clear();
                                    playing=false;
                                }
                                Peak=playing ? Math.Max(peak,Peak*9/10) : 0;
                                int state=v2 ? header&~4 : header;
                                int flags=demand | (hover.Check(hoverPermitted && automatic && (route&2)!=0) ? 2 : 0);
                                if(last!=state || flags!=previousFlags || ++ack>=5) {
                                    string side=route==0 ? "已静音" : route==1 ? "仅 Mac 收音" : route==2 ? "仅 Windows 收音" : "双端共享";
                                    info=!automatic || route==0 ? side :
                                         phase==0 ? "按需待机 · "+side :
                                         phase==1 ? "话筒启动中" :
                                         phase==4 ? "已就绪 · 等待录音" :
                                         phase==3 ? "即将待机 · "+side : "按需收音 · "+side;
                                    tls.WriteByte((byte)(v2 ? 64+flags : 32+route));
                                    previousFlags=flags;
                                    ack=0;
                                }
                                last=state;
                            }
                        }
                    }
                    info="等待 Mac 开启";
                }catch(Exception e){
                    if(e is IOException && info!="正在连接 VB-CABLE") info="共享已断开";
                    else {
                        info="话筒错误 "+e.Message;
                        try{tls.WriteByte(0x13);}catch{}
                    }
                }finally{
                    lock(gate){
                        active=null;
                        Peak=0;
                        if(blocked)info="已在本机停用";
                        idle.Set();
                    }
                }
            }
        }
    }
}
