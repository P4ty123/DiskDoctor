# DiskDoctor

Programma per Windows 10/11 (PowerShell + WinForms) che analizza, testa e cerca di correggere dischi instabili, in particolare SSD NVMe senza DRAM.

## Avvio
Doppio clic su `Avvia DiskDoctor.bat` (chiede i permessi di amministratore).

## Funzioni
- Diagnosi completa: info disco, SMART (Windows + smartmontools), registro eventi (reset NVMe 129, errori disco, BSOD, Kernel-Power 41), scansione rapida.
- Test: scansione superficie in sola lettura (rapida/completa), test scrittura + verifica integrità + latenza 4K, self-test SMART.
- Correzioni (con backup e ripristino): APST NVMe, ASPM PCIe, spegnimento disco, limite/disattivazione HMB, TRIM, Avvio rapido, riparazione file system, DISM + SFC.

Il backup delle impostazioni originali è in `%ProgramData%\DiskDoctor\backup_impostazioni.json`.
