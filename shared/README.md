# Shared HPE scripts

Copies of the two files the dashboard needs but doesn't own. They are shared with other HPE scripts and are
read at run time from `$HOME\Scripts\HPEStorage`, not from here; this folder keeps a copy with the project so
it can be set up on another workstation.

| File | What it is |
| --- | --- |
| `Connect-HPEGroup.ps1` | Logs in to one array (wraps the HPEStorage module's `Connect-HPESAN`). |
| `HPEArrayMap.psd1` | Array name to PowerShell ArrayType (`Nimble` / `Alletra6000`). |

To set up a workstation, copy both to `$HOME\Scripts\HPEStorage`. No credentials or other secrets belong in
either file.
