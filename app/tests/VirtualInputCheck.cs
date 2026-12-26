// Test only. Observe peak levels at the VIRTUAL input. No sample goes to disk.
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Diagnostics;

class VirtualInputCheck {
    [StructLayout(LayoutKind.Sequential, Pack=2)]
    struct Format { public ushort format,channels;public uint rate,byteRate;public ushort align,bits,extra; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct Caps {
        public ushort a,b;public uint version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string name;
        public uint flags;public ushort channels, reserved;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Header { public IntPtr data; public uint size,n; public IntPtr user; public uint flags,loops;public IntPtr next, reserved; }
    [DllImport("winmm.dll")] static extern uint waveInGetNumDevs();
    [DllImport("winmm.dll")] static extern uint waveInGetDevCapsW(UIntPtr device,out Caps caps,int n);
    [DllImport("winmm.dll")] static extern int waveInOpen(out IntPtr h,uint device,ref Format f,IntPtr fn,IntPtr user,uint flags);
    [DllImport("winmm.dll")] static extern int waveInPrepareHeader(IntPtr h,IntPtr b,int n);
    [DllImport("winmm.dll")] static extern int waveInAddBuffer(IntPtr h,IntPtr b,int n);
    [DllImport("winmm.dll")] static extern int waveInStart(IntPtr h);
    [DllImport("winmm.dll")] static extern int waveInReset(IntPtr h);
    [DllImport("winmm.dll")] static extern int waveInUnprepareHeader(IntPtr h,IntPtr b,int n);
    [DllImport("winmm.dll")] static extern int waveInClose(IntPtr h);
    static void Check(int r) { if(r!=0)throw new Exception("waveIn "+r); }
    static void Main(string[] args) {
        try { Run(int.Parse(args[0]),args.Length>1 && args[1]=="--timing"); } catch(Exception e){Console.WriteLine(e.Message);Environment.ExitCode=1;}
    }
    static void Run(int seconds,bool timing) {
        var f=new Format{format=1,channels=1,rate=16000,byteRate=32000,align=2,bits=16};
        IntPtr h=IntPtr.Zero;
        for(uint id=0;id<waveInGetNumDevs();id++){
            Caps caps;
            if(waveInGetDevCapsW((UIntPtr)id,out caps,Marshal.SizeOf(typeof(Caps)))!=0 ||
                !caps.name.StartsWith("CABLE Output (VB-Audio"))continue;
            Console.WriteLine("Measuring "+caps.name);
            Check(waveInOpen(out h,id,ref f,IntPtr.Zero,IntPtr.Zero,0));
            break;
        }
        if(h==IntPtr.Zero)throw new Exception("VB-CABLE not found");
        int n=Marshal.SizeOf(typeof(Header));
        var buffers=new IntPtr[timing ? 20 : 8];
        int size=timing ? 320 : 1600;
        try{
            for(int i=0;i<buffers.Length;i++) {
                IntPtr ptr=buffers[i]=Marshal.AllocHGlobal(n+size);
                Marshal.StructureToPtr(new Header{data=IntPtr.Add(ptr,n),size=(uint)size},ptr,false);
                Check(waveInPrepareHeader(h,ptr,n));Check(waveInAddBuffer(h,ptr,n));
            }
            Check(waveInStart(h));
            var timer=Stopwatch.StartNew();
            if(timing){ Console.WriteLine("START"); Console.Out.Flush(); }
            var levels=new System.Collections.Generic.List<int>();
            int first=-1;
            int peak=0, blocks=0;
            while(timer.Elapsed.TotalSeconds<seconds) {
                for(int i=0;i<buffers.Length;i++){
                    IntPtr ptr=buffers[blocks%buffers.Length];
                    Header b=(Header)Marshal.PtrToStructure(ptr,typeof(Header));
                    if((b.flags&1)==0)break;
                    if(first<0)first=(int)timer.ElapsedMilliseconds;
                    for(int j=0;j<b.n;j+=2)peak=Math.Max(peak,Math.Abs((int)Marshal.ReadInt16(b.data,j)));
                    Check(waveInAddBuffer(h,ptr,n));
                    ++blocks;
                    if(timing){levels.Add(peak);peak=0;}
                    else if(blocks%5==0) {
                        Console.WriteLine("{0:HH:mm:ss.fff} {1}",DateTime.UtcNow,peak);peak=0;
                    }
                }
                Thread.Sleep(timing ? 2 : 9);
            }
            if(timing){
                Console.WriteLine("firstCallback_ms="+first);
                Console.WriteLine("levels="+String.Join(",",levels));
            }
            Console.WriteLine("blocks="+blocks);
        }finally{
            waveInReset(h);
            foreach(IntPtr ptr in buffers)if(ptr!=IntPtr.Zero){waveInUnprepareHeader(h,ptr,n);Marshal.FreeHGlobal(ptr);}
            waveInClose(h);
        }
    }
}
