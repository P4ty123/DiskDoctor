# =====================================================================
#  DiskDoctor - Analisi, test e riparazione dischi (SSD NVMe/SATA, HDD)
#  Per Windows 10/11 - richiede privilegi di amministratore
# =====================================================================
param([switch]$Test)   # -Test: esegue i test automatici (usato da GitHub) invece di aprire la finestra

# Versione: l'ultimo numero viene impostato automaticamente da GitHub a ogni pubblicazione
$DDVersion = '1.0.0'
$DDRepo    = 'P4ty123/DiskDoctor'
$AppDir    = $PSScriptRoot

# ---------- Auto-elevazione ad amministratore ----------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ($Test) { Write-Host 'I test richiedono i privilegi di amministratore.'; exit 2 }
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`""
    exit
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------- Motore in C# (letture/scritture dirette, non bufferizzate) ----------
$csCode = @'
using System;
using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DD
{
    public static class Log
    {
        static ConcurrentQueue<string> q = new ConcurrentQueue<string>();
        static readonly object lk = new object();
        static double progress = -1;
        static string status = "";
        public static volatile bool Cancel;
        public static void Write(string s) { q.Enqueue(s); }
        public static string[] Drain()
        {
            List<string> l = new List<string>(); string s;
            while (q.TryDequeue(out s)) l.Add(s);
            return l.ToArray();
        }
        public static double Progress { get { lock (lk) return progress; } set { lock (lk) progress = value; } }
        public static string Status { get { lock (lk) return status; } set { lock (lk) status = value; } }
    }

    static class Native
    {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool ReadFile(SafeFileHandle h, IntPtr buf, uint n, out uint read, IntPtr ov);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool WriteFile(SafeFileHandle h, IntPtr buf, uint n, out uint written, IntPtr ov);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetFilePointerEx(SafeFileHandle h, long dist, out long newPos, uint method);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint protect);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint type);
    }

    public class ScanResult
    {
        public long BytesRead; public int Chunks; public int Errors; public int Slow; public int VerySlow;
        public double AvgMBs; public double AvgMs; public double MaxMs; public bool Cancelled;
    }

    public class WriteResult
    {
        public long Bytes; public double WriteAvgMBs; public double WriteMinMBs; public double FirstMBs; public double LastMBs;
        public int Stalls; public double ReadAvgMBs; public int VerifyErrors; public int IoErrors;
        public double RandIops; public double RandAvgMs; public double RandP99Ms; public double RandMaxMs; public bool Cancelled;
    }

    public static class DiskTools
    {
        const uint GENERIC_READ = 0x80000000u;
        const uint GENERIC_RW = 0xC0000000u;
        const uint NO_BUFFERING = 0x20000000u;
        const uint NO_BUF_WRITE_THROUGH = 0xA0000000u;

        static string Gb(long off) { return (off / 1073741824.0).ToString("F2") + " GB"; }

        static IntPtr Alloc(int size)
        {
            IntPtr p = Native.VirtualAlloc(IntPtr.Zero, new UIntPtr((uint)size), 0x3000, 4);
            if (p == IntPtr.Zero) throw new Exception("Memoria insufficiente");
            return p;
        }
        static void Free(IntPtr p) { if (p != IntPtr.Zero) Native.VirtualFree(p, UIntPtr.Zero, 0x8000); }

        // ---- Scansione superficie in sola lettura ----
        public static ScanResult SurfaceScan(int disk, long size, bool full)
        {
            const int CH = 4 * 1024 * 1024;
            ScanResult r = new ScanResult();
            SafeFileHandle h = Native.CreateFile("\\\\.\\PhysicalDrive" + disk, GENERIC_READ, 3, IntPtr.Zero, 3, NO_BUFFERING, IntPtr.Zero);
            if (h.IsInvalid) throw new Exception("Impossibile aprire il disco (errore Windows " + Marshal.GetLastWin32Error() + ")");
            IntPtr buf = Alloc(CH);
            try
            {
                long total = size / CH;
                long steps = full ? total : Math.Min(total, 2048);
                Stopwatch sw = new Stopwatch();
                Stopwatch all = Stopwatch.StartNew();
                double sumMs = 0;
                for (long i = 0; i < steps; i++)
                {
                    if (Log.Cancel) { r.Cancelled = true; Log.Write("Scansione interrotta dall'utente."); break; }
                    long idx = full ? i : (steps <= 1 ? 0 : (long)((double)i * (total - 1) / (steps - 1)));
                    long off = idx * CH;
                    long np; uint rd = 0;
                    sw.Restart();
                    bool ok = Native.SetFilePointerEx(h, off, out np, 0);
                    if (ok) ok = Native.ReadFile(h, buf, (uint)CH, out rd, IntPtr.Zero);
                    sw.Stop();
                    int err = ok ? 0 : Marshal.GetLastWin32Error();
                    double ms = sw.Elapsed.TotalMilliseconds;
                    r.Chunks++;
                    if (!ok || rd != CH)
                    {
                        r.Errors++;
                        Log.Write("  [ERRORE] lettura fallita a " + Gb(off) + " (errore Windows " + err + ")");
                        if (r.Errors >= 50) { Log.Write("  Troppi errori: scansione fermata."); break; }
                        continue;
                    }
                    r.BytesRead += rd; sumMs += ms;
                    if (ms > r.MaxMs) r.MaxMs = ms;
                    if (ms > 1000) { r.VerySlow++; if (r.VerySlow <= 30) Log.Write("  [MOLTO LENTO] " + ms.ToString("F0") + " ms a " + Gb(off)); }
                    else if (ms > 150) { r.Slow++; if (r.Slow <= 30) Log.Write("  [lento] " + ms.ToString("F0") + " ms a " + Gb(off)); }
                    if (i % 8 == 0)
                    {
                        Log.Progress = (i + 1) * 100.0 / steps;
                        double sec = all.Elapsed.TotalSeconds;
                        double mbs = sec > 0 ? (r.BytesRead / 1048576.0) / sec : 0;
                        Log.Status = "Scansione: " + Gb(off) + " - " + mbs.ToString("F0") + " MB/s - errori " + r.Errors;
                    }
                }
                int good = r.Chunks - r.Errors;
                r.AvgMs = good > 0 ? sumMs / good : 0;
                r.AvgMBs = sumMs > 0 ? (r.BytesRead / 1048576.0) / (sumMs / 1000.0) : 0;
            }
            finally { Free(buf); h.Dispose(); }
            return r;
        }

        static void Fill(long[] a, long block)
        {
            unchecked
            {
                ulong x = (ulong)(block + 1) * 0x9E3779B97F4A7C15UL ^ 0xD1B54A32D192ED03UL;
                if (x == 0) x = 1;
                for (int i = 0; i < a.Length; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; a[i] = (long)x; }
            }
        }

        // ---- Test scrittura + verifica integrità + latenza 4K casuale ----
        public static WriteResult WriteTest(string path, long totalBytes)
        {
            const int BLK = 16 * 1024 * 1024;
            WriteResult r = new WriteResult();
            long blocks = Math.Max(1, totalBytes / BLK);
            IntPtr buf = Alloc(BLK);
            IntPtr b4 = Alloc(4096);
            long[] arr = new long[BLK / 8];
            long[] chk = new long[BLK / 8];
            List<double> speeds = new List<double>();
            try
            {
                // 1) Scrittura
                Log.Write("Fase 1/3: scrittura di " + (blocks * 16 / 1024.0).ToString("F1") + " GB senza cache...");
                using (SafeFileHandle h = Native.CreateFile(path, GENERIC_RW, 0, IntPtr.Zero, 2, NO_BUF_WRITE_THROUGH, IntPtr.Zero))
                {
                    if (h.IsInvalid) throw new Exception("Impossibile creare il file di test (errore " + Marshal.GetLastWin32Error() + ")");
                    Stopwatch sw = new Stopwatch(); Stopwatch all = Stopwatch.StartNew();
                    for (long b = 0; b < blocks; b++)
                    {
                        if (Log.Cancel) { r.Cancelled = true; break; }
                        Fill(arr, b); Marshal.Copy(arr, 0, buf, arr.Length);
                        uint wr = 0;
                        sw.Restart();
                        bool ok = Native.WriteFile(h, buf, (uint)BLK, out wr, IntPtr.Zero);
                        sw.Stop();
                        if (!ok || wr != BLK)
                        {
                            r.IoErrors++;
                            Log.Write("  [ERRORE] scrittura fallita al blocco " + b + " (errore Windows " + Marshal.GetLastWin32Error() + ")");
                            break;
                        }
                        double ms = Math.Max(0.01, sw.Elapsed.TotalMilliseconds);
                        double mbs = 16.0 / (ms / 1000.0);
                        speeds.Add(mbs); r.Bytes += BLK;
                        if (ms > 2000) { r.Stalls++; if (r.Stalls <= 20) Log.Write("  [BLOCCO] il disco si e' fermato per " + (ms / 1000).ToString("F1") + " s a " + Gb(b * (long)BLK)); }
                        if ((b + 1) % 64 == 0) Log.Write("  scritti " + ((b + 1) * 16 / 1024.0).ToString("F1") + " GB - velocita' attuale " + mbs.ToString("F0") + " MB/s");
                        Log.Progress = (b + 1) * 55.0 / blocks;
                        Log.Status = "Scrittura: " + ((b + 1) * 16 / 1024.0).ToString("F1") + " GB - " + mbs.ToString("F0") + " MB/s";
                    }
                    double sec = all.Elapsed.TotalSeconds;
                    r.WriteAvgMBs = sec > 0 ? (r.Bytes / 1048576.0) / sec : 0;
                }
                if (speeds.Count > 0)
                {
                    double mn = double.MaxValue; foreach (double s in speeds) if (s < mn) mn = s;
                    r.WriteMinMBs = mn;
                    int n1 = Math.Max(1, speeds.Count / 10); double s1 = 0; for (int i = 0; i < n1; i++) s1 += speeds[i]; r.FirstMBs = s1 / n1;
                    int n2 = Math.Max(1, speeds.Count / 4); double s2 = 0; for (int i = speeds.Count - n2; i < speeds.Count; i++) s2 += speeds[i]; r.LastMBs = s2 / n2;
                }
                long written = r.Bytes / BLK;
                if (written == 0 || r.Cancelled) return r;

                // 2) Rilettura e verifica
                Log.Write("Fase 2/3: rilettura e verifica bit per bit...");
                using (SafeFileHandle h = Native.CreateFile(path, GENERIC_READ, 1, IntPtr.Zero, 3, NO_BUFFERING, IntPtr.Zero))
                {
                    if (h.IsInvalid) throw new Exception("Impossibile rileggere il file di test (errore " + Marshal.GetLastWin32Error() + ")");
                    Stopwatch all = Stopwatch.StartNew(); long readBytes = 0;
                    for (long b = 0; b < written; b++)
                    {
                        if (Log.Cancel) { r.Cancelled = true; break; }
                        uint rd = 0;
                        bool ok = Native.ReadFile(h, buf, (uint)BLK, out rd, IntPtr.Zero);
                        if (!ok || rd != BLK)
                        {
                            r.IoErrors++;
                            Log.Write("  [ERRORE] rilettura fallita al blocco " + b + " (errore Windows " + Marshal.GetLastWin32Error() + ")");
                            break;
                        }
                        Marshal.Copy(buf, chk, 0, chk.Length);
                        Fill(arr, b);
                        int bad = 0;
                        for (int i = 0; i < arr.Length; i++) if (arr[i] != chk[i]) bad++;
                        if (bad > 0)
                        {
                            r.VerifyErrors++;
                            if (r.VerifyErrors <= 20) Log.Write("  [CORRUZIONE DATI] blocco a " + Gb(b * (long)BLK) + ": " + bad + " valori diversi da quelli scritti!");
                        }
                        readBytes += rd;
                        Log.Progress = 55 + (b + 1) * 30.0 / written;
                        Log.Status = "Verifica: " + ((b + 1) * 16 / 1024.0).ToString("F1") + " GB";
                    }
                    double sec = all.Elapsed.TotalSeconds;
                    r.ReadAvgMBs = sec > 0 ? (readBytes / 1048576.0) / sec : 0;
                }
                if (r.Cancelled) return r;

                // 3) Latenza letture casuali 4K (qui si vedono i limiti degli SSD senza DRAM)
                Log.Write("Fase 3/3: letture casuali 4K per 10 secondi...");
                using (SafeFileHandle h = Native.CreateFile(path, GENERIC_READ, 1, IntPtr.Zero, 3, NO_BUFFERING, IntPtr.Zero))
                {
                    List<double> lat = new List<double>();
                    Random rnd = new Random(12345);
                    long pages = (written * (long)BLK) / 4096;
                    Stopwatch total = Stopwatch.StartNew(); Stopwatch sw = new Stopwatch();
                    while (total.Elapsed.TotalSeconds < 10 && !Log.Cancel)
                    {
                        long off = (long)(rnd.NextDouble() * pages) * 4096;
                        long np; uint rd = 0;
                        sw.Restart();
                        bool ok = Native.SetFilePointerEx(h, off, out np, 0);
                        if (ok) ok = Native.ReadFile(h, b4, 4096, out rd, IntPtr.Zero);
                        sw.Stop();
                        if (!ok) { r.IoErrors++; Log.Write("  [ERRORE] lettura casuale fallita"); break; }
                        lat.Add(sw.Elapsed.TotalMilliseconds);
                        if (lat.Count % 500 == 0) { Log.Progress = 85 + total.Elapsed.TotalSeconds * 1.5; Log.Status = "Letture casuali 4K..."; }
                    }
                    if (lat.Count > 0)
                    {
                        lat.Sort(); double sum = 0; foreach (double v in lat) sum += v;
                        r.RandAvgMs = sum / lat.Count;
                        r.RandP99Ms = lat[Math.Min(lat.Count - 1, (int)(lat.Count * 0.99))];
                        r.RandMaxMs = lat[lat.Count - 1];
                        r.RandIops = lat.Count / total.Elapsed.TotalSeconds;
                    }
                }
            }
            finally
            {
                Free(buf); Free(b4);
                try { File.Delete(path); } catch { }
            }
            return r;
        }
    }
}
'@
if (-not ('DD.Log' -as [type])) { Add-Type -TypeDefinition $csCode -Language CSharp }

# =====================================================================
#  LIBRERIA DI LAVORO (eseguita in background, fuori dall'interfaccia)
# =====================================================================
$WorkerLib = {
    $ErrorActionPreference = 'Continue'
    $BackupDir  = Join-Path $env:ProgramData 'DiskDoctor'
    $BackupFile = Join-Path $BackupDir 'backup_impostazioni.json'

    $SUB_DISK = '0012ee47-9041-4b5d-9b77-535fba8b1442'
    $SUB_PCIE = '501a4d13-42af-4429-9fd1-a8218c268e20'
    $PW = @{
        DiskIdle  = @{ Sub = $SUB_DISK; Set = '6738e2c4-e8a5-4a42-b16a-e040e769756e'; Name = 'Spegni disco dopo' }
        NvmeIdle1 = @{ Sub = $SUB_DISK; Set = 'd639518a-e56d-4345-8af2-b9f32fb26109'; Name = 'NVMe timeout inattivita primario' }
        NvmeLat1  = @{ Sub = $SUB_DISK; Set = 'fc95af4d-40e7-4b6d-835a-56d131dbc80e'; Name = 'NVMe tolleranza latenza primaria' }
        NvmeIdle2 = @{ Sub = $SUB_DISK; Set = 'd3d55efd-c1ff-424e-9dc3-441be7833010'; Name = 'NVMe timeout inattivita secondario' }
        NvmeLat2  = @{ Sub = $SUB_DISK; Set = 'dbc9e238-6de9-49e3-92cd-8c2b4946b472'; Name = 'NVMe tolleranza latenza secondaria' }
        Noppme    = @{ Sub = $SUB_DISK; Set = 'fc7372b6-ab2d-43ee-8797-15e9841f2cca'; Name = 'NVMe NOPPME' }
        Aspm      = @{ Sub = $SUB_PCIE; Set = 'ee12f906-d277-404b-b6da-e5fa1a576df5'; Name = 'PCIe risparmio energia collegamento' }
    }
    $REG_STORPORT = 'HKLM:\SYSTEM\CurrentControlSet\Control\StorPort'
    $REG_POWER    = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'

    function Write-DD([string]$s) { [DD.Log]::Write($s) }
    function Write-DDHead([string]$t) { Write-DD ''; Write-DD ('=== ' + $t + ' ===   (' + (Get-Date -Format 'HH:mm:ss') + ')') }
    function Format-DDSize([double]$b) {
        if ($b -ge 1TB) { '{0:N2} TB' -f ($b / 1TB) } elseif ($b -ge 1GB) { '{0:N1} GB' -f ($b / 1GB) } else { '{0:N0} MB' -f ($b / 1MB) }
    }
    function ConvertTo-DDNum([string]$s) { $d = $s -replace '[^\d]', ''; if ($d) { [int64]$d } else { 0 } }
    function Get-DDDisk($n) { Get-PhysicalDisk | Where-Object { [string]$_.DeviceId -eq [string]$n } | Select-Object -First 1 }
    function Get-DDLetters($n) {
        Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue |
            Where-Object { ([string]$_.DriveLetter) -match '^[A-Za-z]$' } |
            ForEach-Object { [string]$_.DriveLetter }
    }

    # ------------------------- INFO -------------------------
    function Invoke-DDInfo($n) {
        Write-DDHead "INFORMAZIONI DISCO $n"
        $pd = Get-DDDisk $n
        $d  = Get-Disk -Number $n
        Write-DD ('Modello:          ' + $pd.FriendlyName)
        Write-DD ('Numero di serie:  ' + ([string]$pd.SerialNumber).Trim())
        Write-DD ('Firmware:         ' + $pd.FirmwareVersion)
        Write-DD ('Tipo:             ' + $pd.MediaType + ' - collegamento ' + $pd.BusType)
        Write-DD ('Capacita:         ' + (Format-DDSize $pd.Size))
        Write-DD ('Stato (Windows):  ' + $pd.HealthStatus + ' / ' + (($pd.OperationalStatus) -join ', '))
        $sys = if ($d.IsSystem -or $d.IsBoot) { 'SI (contiene Windows)' } else { 'no' }
        Write-DD ('Disco di sistema: ' + $sys)
        Write-DD ('Settori:          logico ' + $d.LogicalSectorSize + ' B / fisico ' + $d.PhysicalSectorSize + ' B, schema ' + $d.PartitionStyle)
        foreach ($l in (Get-DDLetters $n)) {
            $v = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
            if ($v) { Write-DD ("  Volume ${l}: " + $v.FileSystemLabel + ' [' + $v.FileSystem + '] libero ' + (Format-DDSize $v.SizeRemaining) + ' su ' + (Format-DDSize $v.Size) + ' - salute ' + $v.HealthStatus) }
        }
        $os = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        Write-DD ('Sistema:          ' + $os.ProductName + ' ' + $os.DisplayVersion + ' (build ' + $os.CurrentBuild + '.' + $os.UBR + ')')
        Write-DD 'Controller di archiviazione e driver:'
        Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue |
            Where-Object { $_.DeviceClass -in @('SCSIADAPTER', 'HDC') } |
            ForEach-Object { Write-DD ('  ' + $_.DeviceName + ' - ' + $_.InfName + ' v' + $_.DriverVersion + ' (' + $_.Manufacturer + ')') }
        Show-DDSettings
        return $pd
    }

    # ------------------------- SMART -------------------------
    function Get-DDSmartctl {
        $p = Join-Path $env:ProgramFiles 'smartmontools\bin\smartctl.exe'
        if (Test-Path $p) { $p } else { $null }
    }
    function Invoke-DDSmartctl($n, [string[]]$opts) {
        $exe = Get-DDSmartctl
        if (-not $exe) { return $null }
        $dev = '/dev/sd' + [char](97 + [int]$n)
        $out = @(& $exe @opts $dev 2>&1 | ForEach-Object { "$_" })
        if (($LASTEXITCODE -band 3) -ne 0) {
            $out2 = @(& $exe @opts '-d' 'nvme' $dev 2>&1 | ForEach-Object { "$_" })
            if (($LASTEXITCODE -band 3) -eq 0) { $out = $out2 }
        }
        return , $out
    }

    function Invoke-DDSmart($n) {
        Write-DDHead 'SALUTE DEL DISCO (SMART)'
        $res = @{ Critical = $false; Warn = @() }
        $pd = Get-DDDisk $n
        Write-DD ('Valutazione di Windows: ' + $pd.HealthStatus)
        if ($pd.HealthStatus -ne 'Healthy') { $res.Critical = $true; $res.Warn += "Windows segnala il disco come '$($pd.HealthStatus)'" }

        $rc = $pd | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        if ($rc) {
            $map = [ordered]@{ Temperature = 'Temperatura attuale (C)'; TemperatureMax = 'Temperatura massima (C)'; Wear = 'Usura (%)'; PowerOnHours = 'Ore di accensione';
                StartStopCycleCount = 'Cicli accensione'; ReadErrorsTotal = 'Errori lettura totali'; ReadErrorsUncorrected = 'Errori lettura NON corretti';
                WriteErrorsTotal = 'Errori scrittura totali'; WriteErrorsUncorrected = 'Errori scrittura NON corretti';
                ReadLatencyMax = 'Latenza max lettura (ms)'; WriteLatencyMax = 'Latenza max scrittura (ms)'; FlushLatencyMax = 'Latenza max flush (ms)' }
            foreach ($k in $map.Keys) { if ($null -ne $rc.$k) { Write-DD ('  ' + $map[$k].PadRight(30) + $rc.$k) } }
            if ($rc.Wear -ge 90) { $res.Critical = $true; $res.Warn += "Usura al $($rc.Wear)%: il disco e' a fine vita" }
            if ($rc.ReadErrorsUncorrected -gt 0 -or $rc.WriteErrorsUncorrected -gt 0) { $res.Critical = $true; $res.Warn += 'Errori di lettura/scrittura non correggibili registrati dal disco' }
            if ($rc.Temperature -ge 70) { $res.Warn += "Temperatura alta ($($rc.Temperature) C): rischio rallentamenti/blocchi, serve un dissipatore" }
        }

        $out = Invoke-DDSmartctl $n @('-a')
        if ($null -eq $out) {
            Write-DD "Per i dati SMART completi premi 'Installa smartmontools' e ripeti."
            return $res
        }
        Write-DD '--- Dettaglio smartctl ---'
        foreach ($l in $out) { Write-DD ('  ' + $l) }
        $t = $out -join "`n"
        if ($t -match 'self-assessment test result:\s*(\S+)' -and $Matches[1] -ne 'PASSED') { $res.Critical = $true; $res.Warn += "Autovalutazione SMART: $($Matches[1])" }
        if ($t -match 'Critical Warning:\s*0x([0-9a-fA-F]+)') {
            $cw = [Convert]::ToInt32($Matches[1], 16)
            if ($cw -ne 0) {
                $res.Critical = $true
                $why = @()
                if ($cw -band 1) { $why += 'spazio di riserva esaurito' }
                if ($cw -band 2) { $why += 'temperatura critica' }
                if ($cw -band 4) { $why += 'affidabilita degradata' }
                if ($cw -band 8) { $why += 'disco in sola lettura' }
                if ($cw -band 16) { $why += 'backup memoria volatile guasto' }
                $res.Warn += ('Avviso critico NVMe: ' + ($why -join ', '))
            }
        }
        if ($t -match 'Available Spare:\s*(\d+)%') {
            $sp = [int]$Matches[1]; $th = 10
            if ($t -match 'Available Spare Threshold:\s*(\d+)%') { $th = [int]$Matches[1] }
            if ($sp -le $th) { $res.Critical = $true; $res.Warn += "Riserva celle al $sp% (soglia $th%)" }
        }
        if ($t -match 'Percentage Used:\s*(\d+)%') {
            $pu = [int]$Matches[1]
            if ($pu -ge 90) { $res.Critical = $true; $res.Warn += "Vita utile consumata: $pu%" } elseif ($pu -ge 70) { $res.Warn += "Vita utile consumata: $pu%" }
        }
        if ($t -match 'Media and Data Integrity Errors:\s*([\d,\.]+)') {
            $me = ConvertTo-DDNum $Matches[1]
            if ($me -gt 0) { $res.Critical = $true; $res.Warn += "$me errori di integrita' dei dati sulla memoria flash (guasto hardware)" }
        }
        if ($t -match 'Error Information Log Entries:\s*([\d,\.]+)') {
            $el = ConvertTo-DDNum $Matches[1]
            if ($el -gt 0) { $res.Warn += "$el voci nel registro errori del controller (spesso comandi rifiutati, non sempre gravi)" }
        }
        if ($t -match 'Unsafe Shutdowns:\s*([\d,\.]+)') {
            $us = ConvertTo-DDNum $Matches[1]
            if ($us -gt 50) { $res.Warn += "$us spegnimenti improvvisi: dannosi per gli SSD senza DRAM, evita di staccare la corrente" }
        }
        if ($t -match '(?m)^Temperature:\s*(\d+) Celsius' -and [int]$Matches[1] -ge 70) { $res.Warn += "Temperatura alta: $($Matches[1]) C" }
        foreach ($l in $out) {
            if ($l -match '^\s*\d+\s+(Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|Reported_Uncorrect)\s+0x[0-9a-fA-F]+\s+\d+\s+\d+\s+\S+\s+\S+\s+\S+\s+\S+\s+(\d+)') {
                if ([int64]$Matches[2] -gt 0) { $res.Critical = $true; $res.Warn += "$($Matches[1]) = $($Matches[2]) (settori danneggiati)" }
            }
        }
        return $res
    }

    function Invoke-DDInstallSmart {
        Write-DDHead 'INSTALLAZIONE SMARTMONTOOLS'
        if (Get-DDSmartctl) { Write-DD "smartmontools e' gia' installato."; return }
        $wg = Get-Command winget -ErrorAction SilentlyContinue
        if ($wg) {
            Write-DD 'Installo tramite winget...'
            & winget install --id smartmontools.smartmontools -e --silent --accept-source-agreements --accept-package-agreements 2>&1 |
                ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '[A-Za-z]{3}' } | ForEach-Object { Write-DD ('  ' + $_) }
        }
        if (Get-DDSmartctl) { Write-DD 'Installato correttamente. Ora puoi usare "Salute SMART" e il self-test.' }
        else {
            Write-DD 'Installazione automatica non riuscita (winget assente, es. Windows LTSC).'
            Write-DD 'Apro il download: esegui il file scaricato (Avanti > Avanti > Fine), poi torna qui.'
            Start-Process 'https://sourceforge.net/projects/smartmontools/files/latest/download'
        }
    }

    function Invoke-DDSelfTest($n) {
        Write-DDHead 'SELF-TEST SMART BREVE'
        if (-not (Get-DDSmartctl)) { Write-DD "Serve smartmontools: premi prima 'Installa smartmontools'."; return }
        $o = Invoke-DDSmartctl $n @('-t', 'short')
        foreach ($l in $o) { Write-DD ('  ' + $l) }
        if (($o -join ' ') -notmatch 'Testing has begun|test has begun|Self-test has begun|Self-test started|Short self-test') {
            Write-DD 'Il disco (o il driver) non sembra accettare il self-test. Mostro comunque il registro test:'
        }
        else {
            Write-DD 'Attendo circa 2 minuti...'
            for ($i = 0; $i -lt 30; $i++) {
                if ([DD.Log]::Cancel) { break }
                [DD.Log]::Progress = $i * 100 / 30; [DD.Log]::Status = 'Self-test in corso...'
                Start-Sleep -Seconds 5
            }
        }
        $o = Invoke-DDSmartctl $n @('-l', 'selftest')
        foreach ($l in $o) { Write-DD ('  ' + $l) }
    }

    # ------------------------- EVENTI / CRASH -------------------------
    function Invoke-DDEvents($n, [int]$days = 30) {
        Write-DDHead "REGISTRO EVENTI: ERRORI DISCO E CRASH (ultimi $days giorni)"
        $pd = Get-DDDisk $n
        $start = (Get-Date).AddDays(-$days)
        $providers = 'disk', 'stornvme', 'storahci', 'nvme', 'secnvme', 'iaStorAC', 'iaStorAVC', 'iaStorVD', 'Ntfs', 'Microsoft-Windows-Ntfs',
            'Microsoft-Windows-Kernel-Power', 'Microsoft-Windows-WER-SystemErrorReporting', 'BugCheck'
        $all = New-Object System.Collections.ArrayList
        foreach ($p in $providers) {
            try {
                $ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $p; StartTime = $start; Level = 1, 2, 3 } -MaxEvents 3000 -ErrorAction Stop
                foreach ($e in $ev) { [void]$all.Add($e) }
            } catch { }
        }
        $c = @{ Reset = 0; Retry = 0; BadBlock = 0; Paging = 0; Predict = 0; Removed = 0; Controller = 0; FS = 0; Crash = 0; BugCheck = 0; StorageBug = 0 }
        $desc = @{
            Reset = 'Reset del dispositivo (il disco ha smesso di rispondere)'; Retry = 'Operazione ripetuta (I/O ritentato)'; BadBlock = 'Blocco danneggiato'
            Paging = 'Errore di paging (lettura fallita durante uso)'; Predict = 'Guasto previsto dal disco'; Removed = 'Disco scomparso/scollegato'
            Controller = 'Errore del controller'; FS = 'File system danneggiato o scrittura persa'; Crash = 'Spegnimento/riavvio improvviso'; BugCheck = 'Schermata blu (BSOD)'
        }
        $storageCodes = @{ '7A' = 'KERNEL_DATA_INPAGE_ERROR'; '77' = 'KERNEL_STACK_INPAGE_ERROR'; 'F4' = 'CRITICAL_OBJECT_TERMINATION'; '24' = 'NTFS_FILE_SYSTEM'
            '154' = 'UNEXPECTED_STORE_EXCEPTION'; 'EF' = 'CRITICAL_PROCESS_DIED'; '133' = 'DPC_WATCHDOG_VIOLATION'; '9F' = 'DRIVER_POWER_STATE_FAILURE'; '13' = 'EMPTY_THREAD_REAPER_LIST' }
        $rows = @()
        foreach ($e in ($all | Sort-Object TimeCreated -Descending)) {
            $prov = $e.ProviderName; $id = $e.Id; $msg = [string]$e.Message
            $cat = $null
            if ($prov -match '^(stornvme|storahci|nvme|secnvme|iaStor\w*)$' -and $id -eq 129) { $cat = 'Reset' }
            elseif ($prov -match '^(stornvme|storahci|nvme|secnvme|iaStor\w*)$' -and $id -eq 11) { $cat = 'Controller' }
            elseif ($prov -eq 'disk' -and $id -eq 153) { $cat = 'Retry' }
            elseif ($prov -eq 'disk' -and $id -eq 7) { $cat = 'BadBlock' }
            elseif ($prov -eq 'disk' -and $id -eq 51) { $cat = 'Paging' }
            elseif ($prov -eq 'disk' -and $id -eq 52) { $cat = 'Predict' }
            elseif ($prov -eq 'disk' -and $id -eq 157) { $cat = 'Removed' }
            elseif ($prov -eq 'disk' -and $id -eq 11) { $cat = 'Controller' }
            elseif ($prov -match 'Ntfs' -and $id -in @(55, 98, 130, 137, 140)) { $cat = 'FS' }
            elseif ($prov -eq 'Microsoft-Windows-Kernel-Power' -and $id -eq 41) { $cat = 'Crash' }
            elseif ($prov -match 'SystemErrorReporting|BugCheck' -and $id -eq 1001) { $cat = 'BugCheck' }
            if (-not $cat) { continue }
            $other = $false
            if ($msg -match 'Harddisk(\d+)' -and [int]$Matches[1] -ne [int]$n) { $other = $true }
            $extra = ''
            if ($cat -eq 'BugCheck' -and $msg -match '0x([0-9a-fA-F]{8})') {
                $code = $Matches[1].TrimStart('0').ToUpper()
                $extra = " codice 0x$code"
                if ($storageCodes.ContainsKey($code)) { $extra += ' ' + $storageCodes[$code] + ' (spesso legato a disco/driver)'; $c.StorageBug++ }
            }
            if (-not $other) { $c[$cat]++ }
            $first = (($msg -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
            if ($first.Length -gt 110) { $first = $first.Substring(0, 110) + '...' }
            $rows += ('  ' + $e.TimeCreated.ToString('dd/MM HH:mm') + '  ' + $prov + ' ' + $id + ' - ' + $desc[$cat] + $extra + $(if ($other) { ' (altro disco)' } else { '' }) + "`n      " + $first)
        }
        Write-DD 'Riepilogo:'
        $any = $false
        foreach ($k in $desc.Keys) { if ($c[$k] -gt 0) { $any = $true; Write-DD ('  ' + $desc[$k].PadRight(55) + $c[$k]) } }
        if (-not $any) { Write-DD '  Nessun errore del disco o crash registrato. Ottimo.' }
        if ($c.Reset -gt 0 -and $pd.BusType -eq 'NVMe') {
            $nv = @(Get-PhysicalDisk | Where-Object BusType -eq 'NVMe').Count
            if ($nv -gt 1) { Write-DD "  Nota: hai $nv dischi NVMe, i reset non indicano quale dei due." }
        }
        if ($rows.Count -gt 0) {
            Write-DD 'Eventi piu recenti:'
            $rows | Select-Object -First 25 | ForEach-Object { Write-DD $_ }
        }
        return $c
    }

    # ------------------------- TEST -------------------------
    function Invoke-DDSurface($n, [bool]$full) {
        $d = Get-Disk -Number $n
        Write-DDHead ($(if ($full) { 'SCANSIONE SUPERFICIE COMPLETA' } else { 'SCANSIONE SUPERFICIE RAPIDA' }) + ' (sola lettura, nessun dato modificato)')
        if (-not $full) { Write-DD 'Leggo 2048 punti distribuiti su tutto il disco...' } else { Write-DD ('Leggo tutti i ' + (Format-DDSize $d.Size) + '. Puo richiedere molto tempo.') }
        $r = [DD.DiskTools]::SurfaceScan([int]$n, [int64]$d.Size, $full)
        Write-DD ('Risultato: letti ' + (Format-DDSize $r.BytesRead) + ' in ' + $r.Chunks + ' blocchi')
        Write-DD ('  Velocita media:      ' + [math]::Round($r.AvgMBs) + ' MB/s')
        Write-DD ('  Tempo medio blocco:  ' + [math]::Round($r.AvgMs, 1) + ' ms   (massimo ' + [math]::Round($r.MaxMs) + ' ms)')
        Write-DD ('  Blocchi lenti:       ' + $r.Slow + '   molto lenti (>1s): ' + $r.VerySlow)
        Write-DD ('  Errori di lettura:   ' + $r.Errors)
        if ($r.Errors -gt 0) { Write-DD '  -> Ci sono zone illeggibili: FAI SUBITO UN BACKUP dei dati importanti.' }
        elseif ($r.VerySlow -gt 0 -or $r.Slow -gt 10) { Write-DD '  -> Zone lente: tipico di SSD senza DRAM/QLC con dati scritti da tempo, o di blocchi del controller.' }
        else { Write-DD '  -> Lettura regolare.' }
        return $r
    }

    function Invoke-DDWriteTest($n, [int]$gb) {
        Write-DDHead "TEST SCRITTURA + VERIFICA DATI ($gb GB)"
        $best = $null
        foreach ($l in (Get-DDLetters $n)) {
            $v = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
            if ($v -and $v.FileSystem -in @('NTFS', 'ReFS', 'exFAT') -and (-not $best -or $v.SizeRemaining -gt $best.SizeRemaining)) { $best = $v }
        }
        if (-not $best) { Write-DD 'Nessun volume NTFS/exFAT con lettera su questo disco: test scrittura non possibile.'; return $null }
        $free = [int64]$best.SizeRemaining - 3GB
        $bytes = [int64]$gb * 1GB
        if ($free -lt 1GB) { Write-DD 'Spazio libero insufficiente (servono almeno 4 GB liberi).'; return $null }
        if ($bytes -gt $free) { $bytes = $free; Write-DD ('Spazio limitato: provo con ' + (Format-DDSize $bytes)) }
        $dir = "$($best.DriveLetter):\DiskDoctor_test"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Write-DD ('Uso il volume ' + $best.DriveLetter + ': (file temporaneo, verra cancellato alla fine)')
        try { $r = [DD.DiskTools]::WriteTest((Join-Path $dir 'test.bin'), $bytes) }
        finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
        Write-DD 'Risultati:'
        Write-DD ('  Scrittura media:          ' + [math]::Round($r.WriteAvgMBs) + ' MB/s  (inizio ' + [math]::Round($r.FirstMBs) + ' -> fine ' + [math]::Round($r.LastMBs) + ' MB/s, minimo ' + [math]::Round($r.WriteMinMBs) + ')')
        Write-DD ('  Blocchi del disco (>2s):  ' + $r.Stalls)
        Write-DD ('  Rilettura:                ' + [math]::Round($r.ReadAvgMBs) + ' MB/s')
        Write-DD ('  Errori di verifica dati:  ' + $r.VerifyErrors)
        Write-DD ('  Errori I/O:               ' + $r.IoErrors)
        if ($r.RandIops -gt 0) { Write-DD ('  4K casuali:               ' + [math]::Round($r.RandIops) + ' IOPS, media ' + [math]::Round($r.RandAvgMs, 2) + ' ms, 99% ' + [math]::Round($r.RandP99Ms, 2) + ' ms, max ' + [math]::Round($r.RandMaxMs) + ' ms') }
        if ($r.VerifyErrors -gt 0) { Write-DD '  -> GRAVE: il disco ha restituito dati diversi da quelli scritti. Non fidarti di questo SSD per dati importanti.' }
        elseif ($r.IoErrors -gt 0) { Write-DD "  -> Errori di I/O durante il test: instabilita' confermata." }
        elseif ($r.Stalls -gt 0) { Write-DD '  -> Il disco si blocca sotto carico: tipico degli SSD senza DRAM. Le correzioni APST/HMB possono aiutare.' }
        elseif ($r.FirstMBs -gt 0 -and $r.LastMBs -lt $r.FirstMBs / 4) { Write-DD '  -> Calo forte a fine test: finita la cache SLC (normale per SSD economici, non un guasto).' }
        else { Write-DD '  -> Dati integri, comportamento regolare.' }
        return $r
    }

    # ------------------------- IMPOSTAZIONI / CORREZIONI -------------------------
    function Get-DDScheme { $o = powercfg /getactivescheme; if ("$o" -match '([0-9a-fA-F\-]{36})') { $Matches[1] } else { 'SCHEME_CURRENT' } }
    function Show-DDPowerSetting($key) {
        $s = $PW[$key]
        powercfg -attributes $s.Sub $s.Set -ATTRIB_HIDE 2>$null | Out-Null
        $out = powercfg /query (Get-DDScheme) $s.Sub $s.Set 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
        $hex = @([regex]::Matches(($out -join "`n"), '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value })
        if ($hex.Count -lt 2) { return $null }
        return @{ AC = [Convert]::ToInt64($hex[-2], 16); DC = [Convert]::ToInt64($hex[-1], 16) }
    }
    function Get-DDReg($path, $name) {
        $p = Get-ItemProperty -Path $path -Name $name -ErrorAction SilentlyContinue
        if ($p) { @{ Path = $path; Name = $name; Exists = $true; Value = $p.$name } } else { @{ Path = $path; Name = $name; Exists = $false; Value = $null } }
    }
    function Show-DDSettings {
        Write-DD 'Impostazioni attuali rilevanti:'
        foreach ($k in @('NvmeIdle1', 'NvmeLat1', 'Aspm', 'DiskIdle')) {
            $v = Show-DDPowerSetting $k
            if ($v) { Write-DD ('  ' + $PW[$k].Name.PadRight(40) + 'rete ' + $v.AC + ' / batteria ' + $v.DC) }
        }
        $h1 = Get-DDReg $REG_STORPORT 'HmbAllocationPolicy'; $h2 = Get-DDReg $REG_STORPORT 'HostMemoryBufferBytes'
        Write-DD ('  HMB (memoria host per SSD senza DRAM):   ' + $(if ($h1.Exists) { "policy $($h1.Value)" } else { 'predefinito di Windows' }) + $(if ($h2.Exists) { ', limite ' + [math]::Round($h2.Value / 1MB) + ' MB' } else { '' }))
        $tr = fsutil behavior query DisableDeleteNotify 2>$null | Select-Object -First 1
        Write-DD ('  TRIM: ' + "$tr".Trim() + '  (0 = attivo)')
        $fb = Get-DDReg $REG_POWER 'HiberbootEnabled'
        Write-DD ('  Avvio rapido: ' + $(if ($fb.Exists -and $fb.Value -eq 0) { 'disattivato' } else { 'attivo' }))
    }

    function Save-DDBackup($powerKeys, $regItems) {
        if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
        $bk = @{ Scheme = (Get-DDScheme); Power = @(); Reg = @() }
        if (Test-Path $BackupFile) {
            $old = Get-Content $BackupFile -Raw | ConvertFrom-Json
            $bk.Scheme = $old.Scheme
            foreach ($p in $old.Power) { $bk.Power += @{ Key = $p.Key; AC = $p.AC; DC = $p.DC } }
            foreach ($r in $old.Reg) { $bk.Reg += @{ Path = $r.Path; Name = $r.Name; Exists = $r.Exists; Value = $r.Value } }
        }
        foreach ($k in $powerKeys) {
            if ($bk.Power | Where-Object { $_.Key -eq $k }) { continue }
            $v = Show-DDPowerSetting $k
            if ($v) { $bk.Power += @{ Key = $k; AC = $v.AC; DC = $v.DC } }
        }
        foreach ($ri in $regItems) {
            if ($bk.Reg | Where-Object { $_.Path -eq $ri[0] -and $_.Name -eq $ri[1] }) { continue }
            $bk.Reg += (Get-DDReg $ri[0] $ri[1])
        }
        $bk | ConvertTo-Json -Depth 5 | Set-Content -Path $BackupFile -Encoding UTF8
        Write-DD "Backup delle impostazioni originali salvato in $BackupFile"
    }

    function Set-DDPower($key, [int64]$value) {
        $s = $PW[$key]; $sch = Get-DDScheme
        powercfg -attributes $s.Sub $s.Set -ATTRIB_HIDE 2>$null | Out-Null
        powercfg /setacvalueindex $sch $s.Sub $s.Set $value 2>$null | Out-Null
        $ok = ($LASTEXITCODE -eq 0)
        powercfg /setdcvalueindex $sch $s.Sub $s.Set $value 2>$null | Out-Null
        if ($ok) { Write-DD ('  [OK] ' + $s.Name + ' = ' + $value) } else { Write-DD ('  [--] ' + $s.Name + ': non disponibile su questo sistema, saltato') }
    }
    function Set-DDReg($path, $name, [int64]$value) {
        if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
        New-ItemProperty -Path $path -Name $name -PropertyType DWord -Value $value -Force | Out-Null
        Write-DD "  [OK] $name = $value"
    }

    function Invoke-DDApplyFixes($o, $n) {
        Write-DDHead 'APPLICAZIONE CORREZIONI'
        $pk = @(); $rg = @()
        if ($o.APST) { $pk += 'NvmeIdle1', 'NvmeLat1', 'NvmeIdle2', 'NvmeLat2', 'Noppme' }
        if ($o.ASPM) { $pk += 'Aspm' }
        if ($o.Idle) { $pk += 'DiskIdle' }
        if ($o.HMB64 -or $o.HMBOff) { $rg += , @($REG_STORPORT, 'HmbAllocationPolicy'); $rg += , @($REG_STORPORT, 'HostMemoryBufferBytes') }
        if ($o.Fast) { $rg += , @($REG_POWER, 'HiberbootEnabled') }
        Write-DD 'Creo un punto di ripristino (se attivo nel sistema)...'
        try { Checkpoint-Computer -Description 'DiskDoctor - prima delle correzioni' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop; Write-DD '  [OK] punto di ripristino creato' }
        catch { Write-DD '  [--] punto di ripristino non creato (Ripristino configurazione disattivato o gia creato oggi). Uso il backup interno.' }
        Save-DDBackup $pk $rg

        if ($o.APST) {
            Write-DD 'Disattivo il passaggio dell''SSD NVMe agli stati di basso consumo (APST):'
            Set-DDPower 'NvmeIdle1' 0; Set-DDPower 'NvmeLat1' 0; Set-DDPower 'NvmeIdle2' 0; Set-DDPower 'NvmeLat2' 0; Set-DDPower 'Noppme' 0
        }
        if ($o.ASPM) { Write-DD 'Disattivo il risparmio energetico del collegamento PCIe:'; Set-DDPower 'Aspm' 0 }
        if ($o.Idle) { Write-DD 'Il disco non verra piu spento quando inattivo:'; Set-DDPower 'DiskIdle' 0 }
        if ($o.APST -or $o.ASPM -or $o.Idle) { powercfg /setactive (Get-DDScheme) 2>$null | Out-Null }
        if ($o.HMBOff) {
            Write-DD 'Disattivo l''HMB (l''SSD non usera piu la RAM del PC come cache):'
            Set-DDReg $REG_STORPORT 'HmbAllocationPolicy' 0
        }
        elseif ($o.HMB64) {
            Write-DD 'Limito l''HMB a 64 MB (corregge crash noti di SSD senza DRAM su Windows 11 24H2+):'
            Set-DDReg $REG_STORPORT 'HmbAllocationPolicy' 2
            Set-DDReg $REG_STORPORT 'HostMemoryBufferBytes' 67108864
        }
        if ($o.Fast) { Write-DD 'Disattivo l''Avvio rapido:'; Set-DDReg $REG_POWER 'HiberbootEnabled' 0 }
        if ($o.Trim) {
            Write-DD 'Attivo il TRIM e lo eseguo sui volumi del disco:'
            fsutil behavior set DisableDeleteNotify NTFS 0 2>$null | Out-Null
            fsutil behavior set DisableDeleteNotify ReFS 0 2>$null | Out-Null
            Write-DD '  [OK] TRIM attivo'
            foreach ($l in (Get-DDLetters $n)) {
                try { Optimize-Volume -DriveLetter $l -ReTrim -ErrorAction Stop; Write-DD "  [OK] TRIM eseguito su ${l}:" }
                catch { Write-DD "  [--] ${l}: $($_.Exception.Message)" }
            }
        }
        Write-DD ''
        Write-DD '>>> Fatto. RIAVVIA il PC per rendere effettive tutte le modifiche. <<<'
        Write-DD 'Se qualcosa non ti convince, il pulsante "Ripristina impostazioni originali" annulla tutto.'
    }

    function Invoke-DDRestore {
        Write-DDHead 'RIPRISTINO IMPOSTAZIONI ORIGINALI'
        if (-not (Test-Path $BackupFile)) { Write-DD 'Nessun backup trovato: non e'' stato modificato nulla.'; return }
        $bk = Get-Content $BackupFile -Raw | ConvertFrom-Json
        foreach ($p in $bk.Power) {
            $s = $PW[$p.Key]; if (-not $s) { continue }
            powercfg /setacvalueindex $bk.Scheme $s.Sub $s.Set $p.AC 2>$null | Out-Null
            powercfg /setdcvalueindex $bk.Scheme $s.Sub $s.Set $p.DC 2>$null | Out-Null
            Write-DD ('  [OK] ' + $s.Name + ' ripristinato')
        }
        powercfg /setactive $bk.Scheme 2>$null | Out-Null
        foreach ($r in $bk.Reg) {
            if ($r.Exists) { Set-DDReg $r.Path $r.Name ([int64]$r.Value) }
            else { Remove-ItemProperty -Path $r.Path -Name $r.Name -ErrorAction SilentlyContinue; Write-DD "  [OK] $($r.Name) rimosso (valore predefinito)" }
        }
        Remove-Item $BackupFile -Force
        Write-DD '>>> Ripristino completato. Riavvia il PC. <<<'
    }

    function Invoke-DDRepairFS($n) {
        Write-DDHead 'CONTROLLO E RIPARAZIONE FILE SYSTEM'
        $letters = @(Get-DDLetters $n)
        if ($letters.Count -eq 0) { Write-DD 'Nessun volume con lettera su questo disco.'; return }
        foreach ($l in $letters) {
            $v = Get-Volume -DriveLetter $l -ErrorAction SilentlyContinue
            if (-not $v -or $v.FileSystem -notin @('NTFS', 'ReFS', 'FAT32', 'exFAT')) { continue }
            Write-DD "Controllo ${l}: ($($v.FileSystem))..."
            [DD.Log]::Status = "Controllo ${l}:"
            try {
                $r = Repair-Volume -DriveLetter $l -Scan -ErrorAction Stop
                Write-DD "  Esito scansione: $r"
                if ("$r" -ne 'NoErrorsFound') {
                    Write-DD '  Errori trovati: riparo...'
                    $r2 = Repair-Volume -DriveLetter $l -SpotFix -ErrorAction Stop
                    Write-DD "  Esito riparazione: $r2"
                    if ($env:SystemDrive -eq "${l}:") { Write-DD '  Disco di Windows: se richiesto, la riparazione verra completata al prossimo riavvio.' }
                }
                else { Write-DD '  [OK] nessun errore' }
            }
            catch {
                Write-DD "  Repair-Volume non riuscito ($($_.Exception.Message)), uso chkdsk /scan..."
                & chkdsk "${l}:" /scan 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_ -notmatch '\d+\s*%|percent|percentuale' } | ForEach-Object { Write-DD ('  ' + $_) }
            }
        }
    }

    function Invoke-DDSystemRepair {
        Write-DDHead 'RIPARAZIONE FILE DI WINDOWS (DISM + SFC)'
        Write-DD 'Passo 1/2: DISM (puo richiedere 10-20 minuti)...'
        [DD.Log]::Status = 'DISM in corso...'
        & dism.exe /Online /Cleanup-Image /RestoreHealth 2>&1 | ForEach-Object { "$_".Trim() } |
            Where-Object { $_ -and $_ -notmatch '^\[[=\s\-\.\d%]*\]?$' -and $_ -notmatch '^\[=' } | ForEach-Object { Write-DD ('  ' + $_) }
        Write-DD 'Passo 2/2: SFC...'
        [DD.Log]::Status = 'SFC in corso...'
        $prev = [Console]::OutputEncoding
        try { [Console]::OutputEncoding = [Text.Encoding]::Unicode } catch { }
        & sfc.exe /scannow 2>&1 | ForEach-Object { ("$_" -replace "`0", '').Trim() } |
            Where-Object { $_ -and $_ -notmatch '\d+\s*%' } | ForEach-Object { Write-DD ('  ' + $_) }
        try { [Console]::OutputEncoding = $prev } catch { }
        Write-DD 'Completato. Se SFC ha riparato file, riavvia il PC.'
    }

    # ------------------------- DIAGNOSI COMPLETA -------------------------
    function Invoke-DDDiagnose($n) {
        $pd = Invoke-DDInfo $n
        $sm = Invoke-DDSmart $n
        $ev = Invoke-DDEvents $n 30
        $sc = Invoke-DDSurface $n $false
        $isNvme = ($pd.BusType -eq 'NVMe')
        $unstable = ($ev.Reset + $ev.Retry + $ev.Paging + $ev.StorageBug + $ev.Removed + $ev.Controller) -gt 0 -or $sc.VerySlow -gt 0 -or $sc.Errors -gt 0

        Write-DDHead 'VERDETTO'
        if ($sm.Critical -or $sc.Errors -gt 0 -or $ev.BadBlock -gt 0 -or $ev.Predict -gt 0) {
            Write-DD '[CRITICO] Il disco mostra segni di guasto HARDWARE:'
            foreach ($w in $sm.Warn) { Write-DD "   - $w" }
            if ($sc.Errors -gt 0) { Write-DD "   - $($sc.Errors) zone illeggibili nella scansione" }
            if ($ev.BadBlock -gt 0) { Write-DD "   - $($ev.BadBlock) blocchi danneggiati segnalati da Windows" }
            Write-DD '   -> COPIA SUBITO I DATI IMPORTANTI. Il software puo ridurre i problemi ma non riparare la memoria flash.'
        }
        else {
            Write-DD '[OK] Nessun guasto hardware evidente nella memoria del disco.'
            foreach ($w in $sm.Warn) { Write-DD "[ATTENZIONE] $w" }
        }
        if ($unstable) {
            Write-DD "[ATTENZIONE] Instabilita' rilevata (reset, blocchi o crash legati al disco)."
            if ($isNvme) { Write-DD '   Causa tipica sugli NVMe economici/senza DRAM: gestione energetica (APST/ASPM) e HMB. Ho selezionato le correzioni adatte.' }
        }
        elseif ($ev.Crash -gt 0) {
            Write-DD "[INFO] Ci sono $($ev.Crash) spegnimenti improvvisi, ma senza errori del disco: la causa potrebbe essere altrove (alimentazione, RAM, driver)."
        }
        else { Write-DD "[OK] Nessuna instabilita' registrata negli ultimi 30 giorni." }
        if ($ev.FS -gt 0) { Write-DD "[ATTENZIONE] File system con errori: usa 'Ripara file system del disco'." }
        if ($ev.StorageBug -gt 0) { Write-DD "[ATTENZIONE] Schermate blu legate al disco: dopo le correzioni esegui anche 'Ripara file di Windows'." }
        if ($pd.FirmwareVersion) { Write-DD "[INFO] Firmware $($pd.FirmwareVersion): controlla sul sito del produttore se esiste un aggiornamento (spesso risolve l'instabilita' alla radice)." }
        if (-not (Get-DDSmartctl)) { Write-DD "[INFO] Installa smartmontools per un'analisi SMART piu precisa." }

        $rec = @{
            APST   = ($isNvme -and $unstable)
            ASPM   = $unstable
            Idle   = $unstable
            HMB64  = ($isNvme -and ($ev.Reset + $ev.StorageBug + $ev.Paging + $ev.Controller) -gt 0)
            HMBOff = $false
            Trim   = ($pd.MediaType -ne 'HDD')
            Fast   = $unstable
        }
        $sync.Rec = $rec
        Write-DD ''
        if ($unstable) { Write-DD '>>> Prossimo passo: controlla le caselle selezionate in "3. Correzioni" e premi "Applica correzioni selezionate", poi riavvia.' }
        else { Write-DD ">>> Se noti comunque blocchi o crash, puoi applicare in sicurezza le correzioni APST e ASPM (costano solo un po' di consumo in piu)." }
    }
}
$WorkerLibText = $WorkerLib.ToString()
. $WorkerLib   # disponibile anche nell'interfaccia

# =====================================================================
#  AGGIORNAMENTI (dalle Release di GitHub, pubblicate solo se i test passano)
# =====================================================================
$UpdateLib = {
    function Get-DDLatestRelease([string]$repo) {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        try {
            $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing -TimeoutSec 15 `
                -Headers @{ 'User-Agent' = 'DiskDoctor-Updater'; 'Accept' = 'application/vnd.github+json' }
        }
        catch {
            if ("$($_.Exception.Message)" -match '404') { throw 'Nessuna versione pubblicata su GitHub per ora.' }
            throw
        }
        $asset = @($r.assets | Where-Object { $_.name -eq 'DiskDoctor.zip' }) | Select-Object -First 1
        if (-not $asset) { throw "La versione $($r.tag_name) non contiene DiskDoctor.zip." }
        $v = $null
        if (-not [version]::TryParse(([string]$r.tag_name).TrimStart('v', 'V'), [ref]$v)) { throw "Versione non riconosciuta: $($r.tag_name)" }
        return [pscustomobject]@{ Version = $v; Tag = [string]$r.tag_name; Url = [string]$asset.browser_download_url; Notes = [string]$r.body }
    }
    function Test-DDNewer([string]$latest, [string]$current) { return ([version]$latest -gt [version]$current) }
    function Invoke-DDDownload([string]$url, [string]$dest) {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'DiskDoctor-Updater' } }
        finally { $ProgressPreference = $old }
    }
    # Estrae il pacchetto, controlla che il nuovo DiskDoctor.ps1 sia valido e sostituisce i file nella cartella del programma
    function Install-DDUpdateFromZip([string]$zip, [string]$target) {
        $tmp = Join-Path $env:TEMP ('DiskDoctor_update_' + [guid]::NewGuid().ToString('N'))
        try {
            Expand-Archive -Path $zip -DestinationPath $tmp -Force
            $src = Get-ChildItem -Path $tmp -Recurse -Filter 'DiskDoctor.ps1' | Select-Object -First 1
            if (-not $src) { throw 'Pacchetto non valido: manca DiskDoctor.ps1.' }
            $tok = $null; $errs = $null
            [void][Management.Automation.Language.Parser]::ParseFile($src.FullName, [ref]$tok, [ref]$errs)
            if ($errs -and $errs.Count -gt 0) { throw ('Il nuovo DiskDoctor.ps1 contiene errori: ' + $errs[0].Message) }
            $old = Join-Path $target 'DiskDoctor.ps1'
            if (Test-Path $old) { Copy-Item $old (Join-Path $target 'DiskDoctor.ps1.precedente') -Force }
            foreach ($f in (Get-ChildItem -Path $src.DirectoryName -File)) {
                $dst = Join-Path $target $f.Name
                Copy-Item -Path $f.FullName -Destination $dst -Force
                Unblock-File -Path $dst -ErrorAction SilentlyContinue
            }
        }
        finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
$UpdateLibText = $UpdateLib.ToString()
. $UpdateLib

$SettingsFile = Join-Path $env:ProgramData 'DiskDoctor\impostazioni.json'
function Get-DDAutoUpdate {
    try { if (Test-Path $SettingsFile) { $s = Get-Content $SettingsFile -Raw | ConvertFrom-Json; if ($null -ne $s.AutoUpdate) { return [bool]$s.AutoUpdate } } } catch { }
    return $true
}
function Set-DDAutoUpdate([bool]$on) {
    $dir = Split-Path $SettingsFile
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    @{ AutoUpdate = $on } | ConvertTo-Json | Set-Content -Path $SettingsFile -Encoding UTF8
}

# =====================================================================
#  INTERFACCIA GRAFICA
# =====================================================================
$sync = [hashtable]::Synchronized(@{})
$script:Job = $null
$script:ActionControls = @()

$bg = [Drawing.Color]::FromArgb(30, 32, 36); $panelBg = [Drawing.Color]::FromArgb(40, 43, 48)
$fg = [Drawing.Color]::FromArgb(230, 230, 230); $accent = [Drawing.Color]::FromArgb(0, 120, 215)

$form = New-Object Windows.Forms.Form
$form.Text = "DiskDoctor $DDVersion - Analisi e riparazione dischi"
$form.Size = New-Object Drawing.Size(1180, 780)
$form.MinimumSize = New-Object Drawing.Size(900, 600)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $bg; $form.ForeColor = $fg
$form.Font = New-Object Drawing.Font('Segoe UI', 9)

$tip = New-Object Windows.Forms.ToolTip
$tip.AutoPopDelay = 20000

# --- Barra superiore: scelta disco ---
$top = New-Object Windows.Forms.Panel
$top.Dock = 'Top'; $top.Height = 46; $top.BackColor = $panelBg
$lblDisk = New-Object Windows.Forms.Label
$lblDisk.Text = 'Disco da analizzare:'; $lblDisk.AutoSize = $true; $lblDisk.Location = New-Object Drawing.Point(12, 14)
$cmbDisk = New-Object Windows.Forms.ComboBox
$cmbDisk.DropDownStyle = 'DropDownList'; $cmbDisk.Location = New-Object Drawing.Point(140, 10); $cmbDisk.Width = 760
$cmbDisk.Font = New-Object Drawing.Font('Segoe UI', 10)
$btnRefresh = New-Object Windows.Forms.Button
$btnRefresh.Text = 'Aggiorna elenco'; $btnRefresh.Location = New-Object Drawing.Point(910, 9); $btnRefresh.Size = New-Object Drawing.Size(120, 28)
$btnRefresh.FlatStyle = 'Flat'; $btnRefresh.BackColor = $bg
$top.Controls.AddRange(@($lblDisk, $cmbDisk, $btnRefresh))

# --- Pannello pulsanti a sinistra ---
$flow = New-Object Windows.Forms.FlowLayoutPanel
$flow.Dock = 'Left'; $flow.Width = 350; $flow.FlowDirection = 'TopDown'; $flow.WrapContents = $false
$flow.AutoScroll = $true; $flow.Padding = New-Object Windows.Forms.Padding(10, 6, 6, 6); $flow.BackColor = $panelBg

function Add-Section($text) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $false; $l.Width = 310; $l.Height = 26
    $l.Font = New-Object Drawing.Font('Segoe UI Semibold', 10.5); $l.ForeColor = [Drawing.Color]::FromArgb(120, 190, 255)
    $l.TextAlign = 'BottomLeft'; $l.Margin = New-Object Windows.Forms.Padding(0, 8, 0, 2)
    $flow.Controls.Add($l)
}
function Add-Btn($text, $tipText, $onClick, [switch]$Primary) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Width = 310; $b.Height = 32; $b.FlatStyle = 'Flat'; $b.TextAlign = 'MiddleLeft'
    $b.BackColor = $(if ($Primary) { $accent } else { $bg }); $b.ForeColor = $fg
    $b.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(70, 74, 80)
    if ($Primary) { $b.Font = New-Object Drawing.Font('Segoe UI Semibold', 10); $b.Height = 40 }
    $b.Margin = New-Object Windows.Forms.Padding(0, 2, 0, 2)
    $b.Add_Click($onClick)
    if ($tipText) { $tip.SetToolTip($b, $tipText) }
    $flow.Controls.Add($b)
    $script:ActionControls += $b
    return $b
}
function Add-Check($text, $tipText) {
    $c = New-Object Windows.Forms.CheckBox
    $c.Text = $text; $c.Width = 310; $c.Height = 22; $c.ForeColor = $fg
    $c.Margin = New-Object Windows.Forms.Padding(4, 1, 0, 1)
    if ($tipText) { $tip.SetToolTip($c, $tipText) }
    $flow.Controls.Add($c)
    $script:ActionControls += $c
    return $c
}

# --- Area log a destra ---
$log = New-Object Windows.Forms.TextBox
$log.Multiline = $true; $log.ReadOnly = $true; $log.ScrollBars = 'Vertical'; $log.Dock = 'Fill'
$log.BackColor = [Drawing.Color]::FromArgb(18, 18, 20); $log.ForeColor = [Drawing.Color]::FromArgb(210, 230, 210)
$log.Font = New-Object Drawing.Font('Consolas', 9.5); $log.BorderStyle = 'None'; $log.WordWrap = $true; $log.MaxLength = 0

# --- Barra inferiore ---
$bottom = New-Object Windows.Forms.Panel
$bottom.Dock = 'Bottom'; $bottom.Height = 40; $bottom.BackColor = $panelBg
$bar = New-Object Windows.Forms.ProgressBar
$bar.Location = New-Object Drawing.Point(12, 10); $bar.Size = New-Object Drawing.Size(330, 20)
$lblStatus = New-Object Windows.Forms.Label
$lblStatus.Location = New-Object Drawing.Point(355, 12); $lblStatus.Size = New-Object Drawing.Size(650, 20); $lblStatus.Text = 'Pronto'
$btnStop = New-Object Windows.Forms.Button
$btnStop.Text = 'Interrompi'; $btnStop.Size = New-Object Drawing.Size(110, 28); $btnStop.Anchor = 'Top,Right'
$btnStop.Location = New-Object Drawing.Point(1040, 6); $btnStop.FlatStyle = 'Flat'; $btnStop.Enabled = $false
$btnStop.BackColor = [Drawing.Color]::FromArgb(150, 40, 40)
$bottom.Controls.AddRange(@($bar, $lblStatus, $btnStop))

# --- Funzioni interfaccia ---
function Get-SelDisk {
    if ($cmbDisk.SelectedIndex -lt 0 -or -not $script:Disks) { return $null }
    return $script:Disks[$cmbDisk.SelectedIndex]
}
function Load-Disks {
    $cmbDisk.Items.Clear()
    $script:Disks = @(Get-PhysicalDisk | Sort-Object { [int]$_.DeviceId })
    foreach ($d in $script:Disks) {
        $letters = (@(Get-DDLetters $d.DeviceId) | ForEach-Object { "${_}:" }) -join ' '
        $txt = "Disco $($d.DeviceId)  |  $($d.FriendlyName)  |  $($d.MediaType) $($d.BusType)  |  $(Format-DDSize $d.Size)  |  $letters  |  $($d.HealthStatus)"
        [void]$cmbDisk.Items.Add($txt)
    }
    if ($cmbDisk.Items.Count -gt 0) {
        $idx = 0
        for ($i = 0; $i -lt $script:Disks.Count; $i++) { if ($script:Disks[$i].BusType -eq 'NVMe') { $idx = $i; break } }
        $cmbDisk.SelectedIndex = $idx
    }
}
function Set-Busy([bool]$busy) {
    foreach ($c in $script:ActionControls) { $c.Enabled = -not $busy }
    $cmbDisk.Enabled = -not $busy; $btnRefresh.Enabled = -not $busy
    $btnStop.Enabled = $busy
}
function Start-DDTask([string]$title, [scriptblock]$body, [hashtable]$params) {
    if ($script:Job) { return }
    $d = Get-SelDisk
    if (-not $d) { [Windows.Forms.MessageBox]::Show('Seleziona un disco.', 'DiskDoctor') | Out-Null; return }
    if (-not $params) { $params = @{} }
    $params.Disk = [int]$d.DeviceId
    [DD.Log]::Cancel = $false; [DD.Log]::Progress = -1; [DD.Log]::Status = $title
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('P', $params)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $code = $WorkerLibText + "`n`ntry {`n" + $body.ToString() + "`n} catch { Write-DD ('ERRORE: ' + `$_.Exception.Message) }`n"
    [void]$ps.AddScript($code)
    $script:Job = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke(); Title = $title }
    Set-Busy $true
}
function Confirm-DD($text) {
    return ([Windows.Forms.MessageBox]::Show($text, 'DiskDoctor', 'YesNo', 'Question') -eq 'Yes')
}

# --- Sezione 1: Diagnosi ---
Add-Section '1. Diagnosi'
[void](Add-Btn '  Diagnosi completa automatica' 'Info + SMART + registro errori/crash + scansione rapida. Alla fine propone le correzioni giuste.' {
    Start-DDTask 'Diagnosi completa' { Invoke-DDDiagnose $P.Disk }
} -Primary)
[void](Add-Btn '  Informazioni disco' 'Modello, firmware, volumi, driver e impostazioni attuali.' { Start-DDTask 'Informazioni' { [void](Invoke-DDInfo $P.Disk) } })
[void](Add-Btn '  Salute SMART' 'Usura, errori, temperatura, riserva celle.' { Start-DDTask 'SMART' { [void](Invoke-DDSmart $P.Disk) } })
[void](Add-Btn '  Analizza errori e crash (registro eventi)' 'Cerca reset NVMe, blocchi, schermate blu e spegnimenti anomali degli ultimi 30 giorni.' { Start-DDTask 'Registro eventi' { [void](Invoke-DDEvents $P.Disk 30) } })
[void](Add-Btn '  Installa smartmontools (consigliato)' 'Strumento gratuito per leggere tutti i dati SMART, anche degli NVMe.' { Start-DDTask 'Installazione smartmontools' { Invoke-DDInstallSmart } })

# --- Sezione 2: Test ---
Add-Section '2. Test'
[void](Add-Btn '  Scansione superficie rapida (sola lettura)' 'Legge 2048 punti su tutto il disco (~8 GB). Sicuro: non modifica nulla.' { Start-DDTask 'Scansione rapida' { [void](Invoke-DDSurface $P.Disk $false) } })
[void](Add-Btn '  Scansione superficie completa (sola lettura)' 'Legge TUTTO il disco cercando zone illeggibili o lente. Sicuro ma lungo.' {
    if (Confirm-DD "La scansione completa legge l'intero disco e puo richiedere da pochi minuti (NVMe) a diverse ore (HDD).`nNon modifica alcun dato. Continuare?") {
        Start-DDTask 'Scansione completa' { [void](Invoke-DDSurface $P.Disk $true) }
    }
})
$cmbSize = New-Object Windows.Forms.ComboBox
$cmbSize.DropDownStyle = 'DropDownList'; $cmbSize.Width = 310; $cmbSize.Margin = New-Object Windows.Forms.Padding(0, 4, 0, 0)
[void]$cmbSize.Items.AddRange(@('Dimensione test scrittura: 4 GB (veloce)', 'Dimensione test scrittura: 16 GB', 'Dimensione test scrittura: 48 GB (stress, supera la cache)'))
$cmbSize.SelectedIndex = 1
$flow.Controls.Add($cmbSize); $script:ActionControls += $cmbSize
[void](Add-Btn '  Test scrittura + verifica integrita dati' 'Scrive un file temporaneo, lo rilegge confrontando ogni bit e misura i blocchi del disco. Il file viene poi cancellato.' {
    $gb = @(4, 16, 48)[$cmbSize.SelectedIndex]
    if (Confirm-DD "Verra scritto e poi cancellato un file temporaneo da $gb GB sul disco selezionato.`nI tuoi file non vengono toccati. Continuare?") {
        Start-DDTask 'Test scrittura' { [void](Invoke-DDWriteTest $P.Disk $P.GB) } @{ GB = $gb }
    }
})
[void](Add-Btn '  Self-test SMART breve (circa 2 min)' "Fa eseguire al disco il suo test interno. Richiede smartmontools; alcuni SSD economici non lo supportano." { Start-DDTask 'Self-test' { Invoke-DDSelfTest $P.Disk } })

# --- Sezione 3: Correzioni ---
Add-Section '3. Correzioni'
$cbAPST = Add-Check 'Disattiva risparmio energetico NVMe (APST)' 'Causa n.1 di blocchi/reset sugli NVMe economici: il disco "si addormenta" e non si risveglia in tempo.'
$cbASPM = Add-Check 'Disattiva risparmio energetico PCIe (ASPM)' 'Evita cadute del collegamento PCIe tra scheda madre e SSD.'
$cbIdle = Add-Check 'Non spegnere mai il disco' 'Impedisce a Windows di spegnere il disco dopo inattivita.'
$cbHMB64 = Add-Check 'Limita HMB a 64 MB (SSD senza DRAM)' 'Gli SSD senza DRAM usano la RAM del PC (HMB). Windows 11 24H2 ne assegna di piu e alcuni firmware vanno in crash. 64 MB e'' il valore sicuro.'
$cbHMBOff = Add-Check 'Disattiva HMB del tutto (ultima spiaggia)' 'Da usare solo se i crash continuano anche col limite a 64 MB. Il disco diventa piu lento nelle letture casuali.'
$cbTrim = Add-Check 'Attiva TRIM e ottimizza ora' 'Mantiene veloce l''SSD e riduce i blocchi in scrittura.'
$cbFast = Add-Check 'Disattiva Avvio rapido' 'L''avvio rapido non spegne davvero il PC: con alcuni NVMe causa errori al riavvio.'
$cbTrim.Checked = $true
$cbHMB64.Add_CheckedChanged({ if ($cbHMB64.Checked) { $cbHMBOff.Checked = $false } })
$cbHMBOff.Add_CheckedChanged({ if ($cbHMBOff.Checked) { $cbHMB64.Checked = $false } })
[void](Add-Btn '  Applica correzioni selezionate' 'Salva prima un backup delle impostazioni originali (ripristinabile).' {
    $o = @{ APST = $cbAPST.Checked; ASPM = $cbASPM.Checked; Idle = $cbIdle.Checked; HMB64 = $cbHMB64.Checked; HMBOff = $cbHMBOff.Checked; Trim = $cbTrim.Checked; Fast = $cbFast.Checked }
    if (-not ($o.Values -contains $true)) { [Windows.Forms.MessageBox]::Show('Seleziona almeno una correzione.', 'DiskDoctor') | Out-Null; return }
    if (Confirm-DD "Applico le correzioni selezionate?`nLe impostazioni originali vengono salvate e puoi annullare tutto col pulsante 'Ripristina'.`nServira un riavvio.") {
        Start-DDTask 'Applicazione correzioni' { Invoke-DDApplyFixes $P.Opt $P.Disk } @{ Opt = $o }
    }
} -Primary)
[void](Add-Btn '  Ripara file system del disco' 'Controlla e ripara gli errori NTFS dei volumi su questo disco (come chkdsk).' { Start-DDTask 'Riparazione file system' { Invoke-DDRepairFS $P.Disk } })
[void](Add-Btn '  Ripara file di Windows (DISM + SFC)' 'Utile dopo crash o schermate blu che possono aver danneggiato file di sistema.' {
    if (Confirm-DD "Esegue DISM e SFC (15-30 minuti).`nATTENZIONE: su Windows modificati (es. Atlas OS, Tiny11) puo ripristinare file che quelle versioni hanno modificato di proposito.`nUsalo solo se hai avuto crash/schermate blu. Continuare?") {
        Start-DDTask 'Riparazione Windows' { Invoke-DDSystemRepair }
    }
})
[void](Add-Btn '  Ripristina impostazioni originali' 'Annulla tutte le correzioni applicate da DiskDoctor.' {
    if (Confirm-DD 'Ripristinare le impostazioni originali salvate prima delle correzioni?') { Start-DDTask 'Ripristino' { Invoke-DDRestore } }
})

Add-Section 'Report'
[void](Add-Btn '  Salva report sul Desktop' 'Salva tutto il testo qui a destra in un file .txt sul Desktop.' {
    $f = Join-Path ([Environment]::GetFolderPath('Desktop')) ('DiskDoctor_report_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.txt')
    [IO.File]::WriteAllText($f, $log.Text, [Text.Encoding]::UTF8)
    [Windows.Forms.MessageBox]::Show("Report salvato:`n$f", 'DiskDoctor') | Out-Null
})

# --- Sezione Aggiornamenti ---
function Install-DDUpdate($rel) {
    $lblStatus.Text = "Scarico DiskDoctor $($rel.Version)..."
    $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
    try {
        $zip = Join-Path $env:TEMP 'DiskDoctor_update.zip'
        Invoke-DDDownload $rel.Url $zip
        Install-DDUpdateFromZip $zip $AppDir
        Remove-Item $zip -Force -ErrorAction SilentlyContinue
    }
    catch {
        $form.Cursor = [Windows.Forms.Cursors]::Default; $lblStatus.Text = 'Aggiornamento non riuscito'
        [Windows.Forms.MessageBox]::Show("Aggiornamento non riuscito:`n$($_.Exception.Message)`n`nIl programma attuale non e' stato modificato.", 'DiskDoctor') | Out-Null
        return
    }
    $form.Cursor = [Windows.Forms.Cursors]::Default
    [Windows.Forms.MessageBox]::Show("DiskDoctor aggiornato alla versione $($rel.Version).`nIl programma ora si riavvia.", 'DiskDoctor') | Out-Null
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$(Join-Path $AppDir 'DiskDoctor.ps1')`""
    $form.Close()
}
function Show-DDUpdateOffer($rel) {
    $msg = "E' disponibile DiskDoctor $($rel.Version) (tu hai la $DDVersion).`n`nInstallarla ora? Il programma si riavviera' da solo."
    if (Confirm-DD $msg) { Install-DDUpdate $rel }
}
function Start-DDUpdateCheck {
    $sync.Update = $null; $sync.UpdateError = $null
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('Repo', $DDRepo)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($UpdateLibText + "`ntry { `$sync.Update = Get-DDLatestRelease `$Repo } catch { `$sync.UpdateError = `$_.Exception.Message }")
    $script:UpdJob = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }
}

Add-Section "Aggiornamenti (versione $DDVersion)"
[void](Add-Btn '  Cerca e installa aggiornamenti' 'Controlla su GitHub se esiste una versione piu recente (gia testata) e la installa con un clic.' {
    $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
    try { $rel = Get-DDLatestRelease $DDRepo }
    catch {
        $form.Cursor = [Windows.Forms.Cursors]::Default
        [Windows.Forms.MessageBox]::Show("Impossibile controllare gli aggiornamenti:`n$($_.Exception.Message)", 'DiskDoctor') | Out-Null
        return
    }
    $form.Cursor = [Windows.Forms.Cursors]::Default
    if (Test-DDNewer $rel.Version $DDVersion) { Show-DDUpdateOffer $rel }
    else { [Windows.Forms.MessageBox]::Show("Hai gia' l'ultima versione ($DDVersion).", 'DiskDoctor') | Out-Null }
})
$cbAuto = Add-Check 'Aggiornamenti automatici (controlla all''avvio)' 'A ogni avvio DiskDoctor controlla se c''e una nuova versione e ti propone di installarla.'
$cbAuto.Checked = (Get-DDAutoUpdate)
$cbAuto.Add_CheckedChanged({ try { Set-DDAutoUpdate $cbAuto.Checked } catch { } })

$btnRefresh.Add_Click({ Load-Disks })
$btnStop.Add_Click({ [DD.Log]::Cancel = $true; [DD.Log]::Write('>> Interruzione richiesta... (alcune operazioni di Windows non sono interrompibili)') })

# --- Timer: aggiorna log, progresso e fine lavori ---
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 250
$timer.Add_Tick({
    if ($script:UpdJob -and $script:UpdJob.Handle.IsCompleted) {
        try { [void]$script:UpdJob.PS.EndInvoke($script:UpdJob.Handle) } catch { }
        $script:UpdJob.PS.Dispose(); $script:UpdJob.RS.Dispose()
        $script:UpdJob = $null   # azzerato prima di mostrare finestre (il timer continua a girare)
        $rel = $sync.Update
        if ($rel -and (Test-DDNewer $rel.Version $DDVersion)) {
            if ($script:Job) { [DD.Log]::Write(">> E' disponibile DiskDoctor $($rel.Version): al termine premi 'Cerca e installa aggiornamenti'.") }
            else { Show-DDUpdateOffer $rel }
        }
    }
    $lines = [DD.Log]::Drain()
    if ($lines.Count -gt 0) { $log.AppendText((($lines -join "`r`n") -replace "(?<!`r)`n", "`r`n") + "`r`n") }
    $p = [DD.Log]::Progress
    if ($script:Job) {
        if ($p -ge 0) {
            if ($bar.Style -ne 'Continuous') { $bar.Style = 'Continuous' }
            $bar.Value = [int][Math]::Max(0, [Math]::Min(100, $p))
        }
        elseif ($bar.Style -ne 'Marquee') { $bar.Style = 'Marquee' }
        $lblStatus.Text = [DD.Log]::Status
        if ($script:Job.Handle.IsCompleted) {
            try { [void]$script:Job.PS.EndInvoke($script:Job.Handle) } catch { [DD.Log]::Write('ERRORE: ' + $_.Exception.Message) }
            $errs = @($script:Job.PS.Streams.Error | Select-Object -First 5)
            foreach ($e in $errs) { [DD.Log]::Write('Avviso: ' + $e.ToString()) }
            $script:Job.PS.Dispose(); $script:Job.RS.Dispose()
            $t = $script:Job.Title
            $script:Job = $null
            Set-Busy $false
            $bar.Style = 'Continuous'; $bar.Value = 0
            $lblStatus.Text = "Completato: $t"
            if ($sync.Rec) {
                $r = $sync.Rec
                $cbAPST.Checked = $r.APST; $cbASPM.Checked = $r.ASPM; $cbIdle.Checked = $r.Idle
                $cbHMB64.Checked = $r.HMB64; $cbHMBOff.Checked = $false; $cbTrim.Checked = $r.Trim; $cbFast.Checked = $r.Fast
                $sync.Rec = $null
            }
        }
    }
})

$form.Controls.Add($log)
$form.Controls.Add($flow)
$form.Controls.Add($bottom)
$form.Controls.Add($top)

$form.Add_Shown({
    Load-Disks
    $timer.Start()
    [DD.Log]::Write('Benvenuto in DiskDoctor.')
    [DD.Log]::Write('')
    [DD.Log]::Write('1) Scegli il disco in alto (di solito l''NVMe e'' gia selezionato).')
    [DD.Log]::Write('2) Premi "Diagnosi completa automatica" e aspetta qualche minuto.')
    [DD.Log]::Write('3) Leggi il VERDETTO: le correzioni adatte vengono spuntate da sole. Premi "Applica correzioni selezionate" e riavvia.')
    [DD.Log]::Write('')
    [DD.Log]::Write('Consiglio: installa smartmontools (pulsante a sinistra) per dati SMART completi.')
    [DD.Log]::Write('Passa il mouse sopra ogni pulsante per una spiegazione.')
    if ($cbAuto.Checked) { Start-DDUpdateCheck }
})
$form.Add_FormClosing({
    if ($script:Job) {
        if (-not (Confirm-DD "Un'operazione e' in corso. Chiudere comunque?")) { $_.Cancel = $true; return }
        [DD.Log]::Cancel = $true
    }
    $timer.Stop()
})

# =====================================================================
#  TEST AUTOMATICI (DiskDoctor.ps1 -Test) - eseguiti da GitHub su Windows
# =====================================================================
if ($Test) {
    $script:TestLines = New-Object System.Collections.ArrayList
    $script:Fails = 0
    function Out-TT([string]$s) { Write-Host $s; [void]$script:TestLines.Add($s) }
    function Out-TTLog { foreach ($l in [DD.Log]::Drain()) { Out-TT ('    | ' + $l) } }
    function Invoke-TT([string]$name, [scriptblock]$body) {
        Out-TT ''; Out-TT ">>> TEST: $name"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            $msg = & $body
            Out-TTLog
            Out-TT ("[PASS] $name (" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " s)" + $(if ($msg) { " - $msg" } else { '' }))
        }
        catch {
            Out-TTLog
            $script:Fails++
            Out-TT "[FAIL] $name - $($_.Exception.Message)"
        }
    }
    function Assert-TT([bool]$cond, [string]$what) { if (-not $cond) { throw "verifica fallita: $what" } }

    Out-TT "DiskDoctor $DDVersion - test automatici su $((Get-CimInstance Win32_OperatingSystem).Caption) / PowerShell $($PSVersionTable.PSVersion)"
    $sysDisk = [int](Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':'))).DiskNumber
    Out-TT "Disco di sistema: $sysDisk"

    Invoke-TT 'Motore C# compilato' {
        Assert-TT ([bool]('DD.DiskTools' -as [type])) 'tipo DD.DiskTools'
        Assert-TT ([bool]('DD.Log' -as [type])) 'tipo DD.Log'
    }
    Invoke-TT 'Interfaccia grafica costruita' {
        Assert-TT ($form.Controls.Count -ge 4) 'pannelli principali'
        $texts = @($flow.Controls | ForEach-Object { $_.Text.Trim() })
        foreach ($t in @('Diagnosi completa automatica', 'Applica correzioni selezionate', 'Ripristina impostazioni originali', 'Cerca e installa aggiornamenti')) {
            Assert-TT ($texts -contains $t) "pulsante '$t'"
        }
        "$($flow.Controls.Count) controlli"
    }
    Invoke-TT 'Elenco dischi' {
        Load-Disks
        Assert-TT ($cmbDisk.Items.Count -ge 1) 'almeno un disco'
        "$($cmbDisk.Items.Count) dischi: " + ($cmbDisk.Items -join ' // ')
    }
    Invoke-TT 'Informazioni disco' { $pd = Invoke-DDInfo $sysDisk; Assert-TT ($null -ne $pd) 'disco trovato' }
    Invoke-TT 'Salute SMART' { $s = Invoke-DDSmart $sysDisk; Assert-TT ($s -is [hashtable]) 'risultato SMART' }
    Invoke-TT 'Registro eventi' { $c = Invoke-DDEvents $sysDisk 7; Assert-TT ($c -is [hashtable] -and $c.ContainsKey('Reset')) 'conteggi eventi' }
    Invoke-TT 'Scansione superficie rapida (sola lettura)' {
        $r = Invoke-DDSurface $sysDisk $false
        Assert-TT ($r.BytesRead -gt 0) 'dati letti'
        Assert-TT ($r.Errors -eq 0) 'nessun errore di lettura'
        "$([math]::Round($r.AvgMBs)) MB/s"
    }
    Invoke-TT 'Diagnosi completa automatica' {
        $sync.Rec = $null
        Invoke-DDDiagnose $sysDisk
        Assert-TT ($sync.Rec -is [hashtable]) 'correzioni consigliate prodotte'
    }
    Invoke-TT 'Test scrittura + verifica integrita (1 GB)' {
        $r = Invoke-DDWriteTest $sysDisk 1
        Assert-TT ($null -ne $r) 'test eseguito'
        Assert-TT ($r.Bytes -ge 1GB) 'scritto 1 GB'
        Assert-TT ($r.VerifyErrors -eq 0 -and $r.IoErrors -eq 0) 'nessun errore'
        Assert-TT (-not (Test-Path "$env:SystemDrive\DiskDoctor_test")) 'file temporaneo cancellato'
        "scrittura $([math]::Round($r.WriteAvgMBs)) MB/s, 4K $([math]::Round($r.RandIops)) IOPS"
    }
    Invoke-TT 'Correzioni + ripristino impostazioni originali' {
        if (Test-Path $BackupFile) { Remove-Item $BackupFile -Force }
        $before = @{}
        foreach ($k in @('HmbAllocationPolicy', 'HostMemoryBufferBytes')) { $before[$k] = Get-DDReg $REG_STORPORT $k }
        $before['HiberbootEnabled'] = Get-DDReg $REG_POWER 'HiberbootEnabled'
        Invoke-DDApplyFixes @{ APST = $true; ASPM = $true; Idle = $true; HMB64 = $true; HMBOff = $false; Trim = $false; Fast = $true } $sysDisk
        Assert-TT ((Get-DDReg $REG_STORPORT 'HmbAllocationPolicy').Value -eq 2) 'HMB policy = 2'
        Assert-TT ((Get-DDReg $REG_STORPORT 'HostMemoryBufferBytes').Value -eq 67108864) 'HMB = 64 MB'
        Assert-TT ((Get-DDReg $REG_POWER 'HiberbootEnabled').Value -eq 0) 'Avvio rapido disattivato'
        Assert-TT (Test-Path $BackupFile) 'backup salvato'
        Invoke-DDRestore
        Assert-TT (-not (Test-Path $BackupFile)) 'backup consumato'
        foreach ($k in @('HmbAllocationPolicy', 'HostMemoryBufferBytes')) {
            $now = Get-DDReg $REG_STORPORT $k
            Assert-TT ($now.Exists -eq $before[$k].Exists -and "$($now.Value)" -eq "$($before[$k].Value)") "$k ripristinato"
        }
        $now = Get-DDReg $REG_POWER 'HiberbootEnabled'
        Assert-TT ($now.Exists -eq $before['HiberbootEnabled'].Exists -and "$($now.Value)" -eq "$($before['HiberbootEnabled'].Value)") 'Avvio rapido ripristinato'
    }
    Invoke-TT 'Aggiornamenti: confronto versioni' {
        Assert-TT (Test-DDNewer '1.0.10' '1.0.9') '1.0.10 > 1.0.9'
        Assert-TT (-not (Test-DDNewer '1.0.0' '1.0.0')) 'stessa versione'
        Assert-TT (-not (Test-DDNewer '0.9.5' '1.0.0')) 'versione vecchia'
    }
    Invoke-TT 'Aggiornamenti: installazione da pacchetto' {
        $w = Join-Path $env:TEMP ('dd_tt_' + [guid]::NewGuid().ToString('N'))
        $pkg = Join-Path $w 'pkg'; $dst = Join-Path $w 'app'
        New-Item -ItemType Directory -Path $pkg, $dst -Force | Out-Null
        Copy-Item (Join-Path $AppDir 'DiskDoctor.ps1') $pkg
        Set-Content (Join-Path $pkg 'Leggimi.txt') 'nuova versione'
        Set-Content (Join-Path $dst 'DiskDoctor.ps1') '# vecchia versione'
        Compress-Archive -Path (Join-Path $pkg '*') -DestinationPath (Join-Path $w 'DiskDoctor.zip')
        Install-DDUpdateFromZip (Join-Path $w 'DiskDoctor.zip') $dst
        Assert-TT ((Get-Item (Join-Path $dst 'DiskDoctor.ps1')).Length -gt 10000) 'programma sostituito'
        Assert-TT ((Get-Content (Join-Path $dst 'Leggimi.txt') -Raw) -match 'nuova versione') 'file aggiuntivi copiati'
        Assert-TT (Test-Path (Join-Path $dst 'DiskDoctor.ps1.precedente')) 'copia della versione precedente'
        # un pacchetto rotto non deve toccare il programma installato
        Set-Content (Join-Path $pkg 'DiskDoctor.ps1') 'function rotta {'
        Remove-Item (Join-Path $w 'DiskDoctor.zip')
        Compress-Archive -Path (Join-Path $pkg '*') -DestinationPath (Join-Path $w 'DiskDoctor.zip')
        $rejected = $false
        try { Install-DDUpdateFromZip (Join-Path $w 'DiskDoctor.zip') $dst } catch { $rejected = $true }
        Assert-TT $rejected 'pacchetto con errori rifiutato'
        Assert-TT ((Get-Item (Join-Path $dst 'DiskDoctor.ps1')).Length -gt 10000) 'programma intatto dopo pacchetto rotto'
        Remove-Item $w -Recurse -Force
    }
    Invoke-TT 'Aggiornamenti: collegamento a GitHub' {
        try { $rel = Get-DDLatestRelease $DDRepo; "ultima versione pubblicata: $($rel.Version)" }
        catch { if ("$($_.Exception.Message)" -match 'Nessuna versione pubblicata') { 'nessuna versione pubblicata ancora' } else { throw } }
    }

    Out-TT ''
    if ($script:Fails -eq 0) { Out-TT '=== TUTTI I TEST SUPERATI ===' } else { Out-TT "=== $($script:Fails) TEST FALLITI ===" }
    try { [IO.File]::WriteAllLines((Join-Path $AppDir 'DiskDoctor_test_report.txt'), [string[]]$script:TestLines, [Text.Encoding]::UTF8) } catch { }
    $timer.Dispose(); $form.Dispose()
    exit $script:Fails
}

try { [Windows.Forms.Application]::EnableVisualStyles(); [void]$form.ShowDialog() }
catch { [Windows.Forms.MessageBox]::Show("Errore imprevisto:`n$($_.Exception.Message)", 'DiskDoctor') | Out-Null }
