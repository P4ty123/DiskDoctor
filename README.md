# DiskDoctor

Programma per Windows 10/11 (PowerShell + WinForms) che analizza, testa e cerca di correggere dischi instabili, in particolare SSD NVMe senza DRAM.

## Avvio
Doppio clic su `Avvia DiskDoctor.bat` (chiede i permessi di amministratore).

## Funzioni
- Diagnosi completa: info disco, SMART (Windows + smartmontools), registro eventi (reset NVMe 129, errori disco, BSOD, Kernel-Power 41), scansione rapida.
- Test: scansione superficie in sola lettura (rapida/completa), test scrittura + verifica integrità + latenza 4K, self-test SMART.
- Correzioni (con backup e ripristino): APST NVMe, ASPM PCIe, spegnimento disco, limite/disattivazione HMB, TRIM, Avvio rapido, riparazione file system, DISM + SFC.

Il backup delle impostazioni originali è in `%ProgramData%\DiskDoctor\backup_impostazioni.json`.

## Aggiornamenti
Nella sezione **Aggiornamenti** c'è il pulsante *Cerca e installa aggiornamenti* e la casella *Aggiornamenti automatici* (attiva di serie): a ogni avvio il programma controlla l'ultima Release su GitHub e propone di installarla con un clic, poi si riavvia da solo. La versione precedente resta salvata come `DiskDoctor.ps1.precedente`.

## Test automatici
A ogni modifica GitHub Actions esegue `DiskDoctor.ps1 -Test` su Windows Server 2022 e 2025 (sintassi, analisi statica, informazioni disco, SMART, registro eventi, scansione superficie, test scrittura + verifica, applicazione e ripristino delle correzioni, installazione degli aggiornamenti). Solo se tutti i test passano, sul branch `main` viene pubblicata una nuova Release con `DiskDoctor.zip`, che è quella scaricata dal pulsante di aggiornamento.
