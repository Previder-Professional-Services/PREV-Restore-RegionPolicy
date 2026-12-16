<div align="center">

# 🛠️ Restore-RegionPolicy

**Safely undo the `IntegratedServicesRegionPolicySet.json` patch for the Windows *"Continue to sign in"* prompt and put back the original file and permissions.**

[![PowerShell 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)](#-reference)
[![Windows 11](https://img.shields.io/badge/Windows-11-0078D4?logo=windows11&logoColor=white)](#-reference)
[![Recast Application Workspace](https://img.shields.io/badge/Recast-Application%20Workspace-6C2BD9)](#-recast-application-workspace)
[![Intune Remediations](https://img.shields.io/badge/Intune-Remediations-0078D4?logo=microsoftintune&logoColor=white)](#-intune-remediations)
<br>
[![License: MIT](https://img.shields.io/github/license/Previder-Professional-Services/PREV-Restore-RegionPolicy?color=yellow)](LICENSE)
[![Last commit](https://img.shields.io/github/last-commit/Previder-Professional-Services/PREV-Restore-RegionPolicy)](https://github.com/Previder-Professional-Services/PREV-Restore-RegionPolicy/commits/main)
[![Repo size](https://img.shields.io/github/repo-size/Previder-Professional-Services/PREV-Restore-RegionPolicy)](https://github.com/Previder-Professional-Services/PREV-Restore-RegionPolicy)

[The problem](#-the-problem) · [Supported fix](#-the-supported-fix-autoacceptssopermission) · [How it works](#-how-the-restore-works) · [Undo ViVeTool](#-used-vivetool-undo-it-first) · [Recast](#-recast-application-workspace) · [Intune](#-intune-remediations) · [Reference](#-reference)

</div>

---

## ⚡ TL;DR

| | |
|---|---|
| **What** | Restores `C:\Windows\System32\IntegratedServicesRegionPolicySet.json` (and the `SysWOW64` copy) after it was edited to suppress the *"Continue to sign in"* prompt. |
| **Why** | Editing this protected Windows file is unsupported and can break servicing / Windows Update. Microsoft now offers a supported setting instead. |
| **When it acts** | Only when the patch log shows the file was changed **and** the file really differs from the original. Otherwise it does nothing. Not even a log line. |
| **Where** | [Recast Application Workspace](#-recast-application-workspace) package or [Intune Remediations](#-intune-remediations). |
| **Used ViVeTool?** | [`Reset-ViVeToolSsoFeatures.ps1`](#-used-vivetool-undo-it-first) removes those feature overrides as well. |

---

## ❓ The problem

On Windows 11 devices in the **European Economic Area (EEA)**, users get a *"Continue to sign in"* prompt before apps such as Edge or Company Portal may use single sign-on (SSO) with the Windows account. Microsoft introduced this for the EU **Digital Markets Act (DMA)**: SSO between apps now requires the user's consent.

Rudy Ooms traced this prompt to a protected Windows file:

```text
C:\Windows\System32\IntegratedServicesRegionPolicySet.json
```

The file holds region-based rules for Windows features. The **`Automatic app sign-in`** entry has a `disabled` list of country codes (`NL`, `DE`, `BE`, …). When the device region is in that list, Windows asks for consent first.

📖 **Original article:** [The "Continue to Sign in Prompt" That breaks the SSO, Part 1 (call4cloud.nl)](https://call4cloud.nl/continue-to-sign-in-prompt-sso-dma/)

### 🧨 How the damage was caused

A widely shared workaround removed the device's country code from that `disabled` list with a PowerShell script running as SYSTEM:

```mermaid
flowchart LR
    A["1 · takeown + icacls<br/>SYSTEM: Full control"] --> B["2 · Copy to .bak<br/>overwritten every run"]
    B --> C["3 · Remove e.g. NL from<br/>Automatic app sign-in"]
    C --> D["4 · Rewrite JSON<br/>reformatted + UTF-8 BOM"]
    D --> E["5 · Owner back to<br/>TrustedInstaller"]
    classDef step fill:#334155,stroke:#94a3b8,color:#ffffff
    classDef harm fill:#b91c1c,stroke:#fca5a5,color:#ffffff,stroke-width:2px
    class A,B,E step
    class C,D harm
```

<sub>🟥 Red = the steps that changed the protected Windows file.</sub>

That left several problems behind:

| Side effect | Why it matters |
|---|---|
| 📝 **Content changed**: one region removed, whole file reformatted (≈40 KB → ≈285 KB) with a UTF-8 BOM | The file no longer matches the hash in the Windows component manifest. |
| 🔗 **WinSxS changed too** | `System32\IntegratedServicesRegionPolicySet.json` is a **hard link** to the copy in `C:\Windows\WinSxS`. Writing the file also changed Windows' own repair source, so `sfc` alone cannot fix it. |
| 💾 **Backup lost** | The `.bak` was overwritten on every run, so after the second run it contained the *patched* file. |
| 🔐 **Permissions changed** | SYSTEM kept an explicit *Full control* entry. After failed runs the owner could even stay SYSTEM instead of TrustedInstaller. |

> [!WARNING]
> Readers of the call4cloud articles reported **Windows Update failures** (`0x80070302`, `0x800f081f`) and CBS hash-mismatch errors on this file after the edit. Monthly cumulative updates may also replace the file again.

---

## ✅ The supported fix: AutoAcceptSsoPermission

> [!IMPORTANT]
> The **Microsoft-supported** way to get automatic SSO consent is now the **`AutoAcceptSsoPermission`** policy. Use it instead of editing the JSON file. Restore the file first with this script, then set this key:
>
> | Key | Name | Type | Value |
> |---|---|---|---|
> | `HKLM\SOFTWARE\Policies\Microsoft\Windows\AAD` | `AutoAcceptSsoPermission` | `REG_DWORD` | `1` |
>
> Supported from Windows 11 24H2 (build 26100.8875) and 25H2 (build 26200.8875), July 2026 update or later, on Microsoft Entra-managed devices.
>
> 📖 [AutoAcceptSsoPermission: The Continue to Sign In Prompt Fix (call4cloud.nl)](https://call4cloud.nl/continue-to-sign-in-prompt-autoacceptssopermission/)

> [!TIP]
> Disabled the DMA SSO features with **ViVeTool** instead? [Undo that first](#-used-vivetool-undo-it-first) on devices that get this key.

---

## 🔄 How the restore works

The script decides per file (`System32` **and** `SysWOW64`, because a 32-bit agent may have patched the latter) whether a repair is needed, and from which source.

```mermaid
flowchart TD
    S([Start]) --> L{"Patch log shows<br/>a change?"}
    L -- No --> N0(["✅ Nothing to do<br/>exit 0, no log written"])
    L -- Yes --> F{"File differs from an<br/>original of the SAME build?"}
    F -- No --> P{"Permissions still<br/>changed by the patch?"}
    P -- No --> N0
    P -- Yes --> PERM["Restore original permissions"]
    F -- Yes --> B{"1️⃣ .bak valid<br/>and same build?"}
    B -- Yes --> R["Copy original back<br/>(byte for byte)"]
    B -- No --> W{"2️⃣ Windows copy valid?<br/>SysWOW64 / WinSxS"}
    W -- Yes --> R
    W -- No --> D["3️⃣ DISM /RestoreHealth<br/>+ sfc /scanfile"]
    R --> PERM
    D --> PERM
    PERM --> V{"Owner TrustedInstaller<br/>+ original DACL?"}
    V -- Yes --> OK(["✅ exit 0"])
    V -- No --> ERR(["❌ exit 1"])
    classDef start fill:#334155,stroke:#94a3b8,color:#ffffff
    classDef check fill:#1e3a8a,stroke:#93c5fd,color:#ffffff
    classDef action fill:#6d28d9,stroke:#c4b5fd,color:#ffffff
    classDef ok fill:#15803d,stroke:#86efac,color:#ffffff
    classDef err fill:#b91c1c,stroke:#fca5a5,color:#ffffff
    class S start
    class L,F,P,B,W,V check
    class R,D,PERM action
    class N0,OK ok
    class ERR err
```

<sub>🟦 Check · 🟪 Action · 🟩 Done · 🟥 Error</sub>

<details>
<summary><b>🔎 What counts as "an original of the same build"?</b></summary>
<br>

The file's `version` field is always `1.0`, so it says nothing about the build. A candidate is accepted only when:

- everything **except** the `Automatic app sign-in` region list is identical to the current file, so it comes from the same Windows build;
- its region list contains at least every region the current file has, so it is not a *more* patched copy;
- it has **no** UTF-8 BOM (the patch always wrote one in Windows PowerShell 5.1);
- it is not byte-identical to the current file (which proves nothing, e.g. a hard link or a patched `.bak`).

A `.bak` from an older build (for example after a Windows update replaced the file) is skipped and logged.

</details>

<details>
<summary><b>🔐 Which permissions are restored?</b></summary>
<br>

The original permissions, taken from an unmodified Windows 11 25H2 device (identical for `System32` and `SysWOW64`):

| Principal | Rights |
|---|---|
| Owner and group | `NT SERVICE\TrustedInstaller` |
| `NT SERVICE\TrustedInstaller` | Full control |
| `SYSTEM`, `Administrators`, `Users` | Read & execute |
| `ALL APPLICATION PACKAGES`, `ALL RESTRICTED APPLICATION PACKAGES` | Read & execute |
| Inheritance | Disabled (protected DACL) |

The owner is set **before** the DACL. Otherwise SYSTEM is read-only by the time it tries to change the owner, and that fails with *access denied*.

</details>

---

## 📦 Which script do I use?

| Platform | Script | Parameters |
|---|---|---|
| 🟣 **Recast Application Workspace** | [`Restore-RegionPolicy.ps1`](Restore-RegionPolicy.ps1) | Passed as **arguments** in the package action |
| 🔵 **Intune Remediations**: detection | [`Intune/Detect-RegionPolicy.ps1`](Intune/Detect-RegionPolicy.ps1) | Set in the **CONFIGURATION** block at the top |
| 🔵 **Intune Remediations**: remediation | [`Intune/Remediate-RegionPolicy.ps1`](Intune/Remediate-RegionPolicy.ps1) | Set in the **CONFIGURATION** block at the top |
| 🧹 **Undo ViVeTool** (Recast or Intune) | [`Reset-ViVeToolSsoFeatures.ps1`](Reset-ViVeToolSsoFeatures.ps1) | Optional `-LogDir` argument, see [Used ViVeTool?](#-used-vivetool-undo-it-first) |

> [!NOTE]
> `Remediate-RegionPolicy.ps1` is the same script as `Restore-RegionPolicy.ps1`. Only the header and the default values of `-LogDir` and `-PatchLog` differ, because Intune cannot pass parameters.

---

## 🟣 Recast Application Workspace

1. **Variable.** Make sure your customer folder variable exists (for example `${KlantDir}`) under **Manage → Workspace → Variables**.
2. **Package.** Create a package with an action set that runs on the device.
3. **Action.** Add a **Run uploaded script** action, upload `Restore-RegionPolicy.ps1` and configure it:

   | Field | Value |
   |---|---|
   | Script engine | Windows PowerShell |
   | Arguments | `-LogDir "${KlantDir}\Logs" -PatchLog "${KlantDir}\Logs\RegionPolicyPatch.log"` |
   | Engine arguments | `-NoProfile -ExecutionPolicy Bypass` |
   | Context | **Device** (runs as SYSTEM) |
   | Display | Hidden |
   | Success return codes | `0` |

4. **Filter (recommended).** Add a **File exists** filter on `${KlantDir}\Logs\RegionPolicyPatch.log`, so the package only targets devices where the patch ran.
5. **Pilot.** Assign it to one patched test device and check `${KlantDir}\Logs\RegionPolicyPatch.log`.

> [!TIP]
> A trailing backslash such as `"${KlantDir}\Logs\"` breaks Windows quoting (`\"` escapes the quote). The script handles it, but it is cleaner to leave the trailing backslash out. If Recast does not substitute the variable (a literal `${KlantDir}` or just `\Logs`), the script ignores the path instead of logging to a wrong location.

---

## 🔵 Intune Remediations

> [!NOTE]
> Intune Remediations require Windows Enterprise E3/E5 (or Education A3/A5, or Windows 365 Enterprise) licensing.

1. **Configure both scripts.** Edit the **CONFIGURATION** block at the top of `Detect-RegionPolicy.ps1` **and** `Remediate-RegionPolicy.ps1`, with the same values in both:

   ```powershell
   # ======================= CONFIGURATION (edit before uploading) =======================
   [string]$LogDir   = 'C:\ProgramData\RegionPolicyPatch\Logs',
   [string]$PatchLog = 'C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log',
   ```

   `PatchLog` must point to the log of the original patch script. Use `;` to list several locations.

2. **Create the remediation.** In the Intune admin center go to **Devices → Scripts and remediations → Remediations → Create**:

   | Setting | Value |
   |---|---|
   | Detection script file | `Detect-RegionPolicy.ps1` |
   | Remediation script file | `Remediate-RegionPolicy.ps1` |
   | Run this script using the logged-on credentials | **No** (runs as SYSTEM) |
   | Enforce script signature check | No, unless you sign the scripts |
   | Run script in 64-bit PowerShell | **Yes** |

3. **Assign and schedule.** Assign it to a pilot group first, for example with a daily schedule.
4. **Monitor.** Check the **Pre-remediation detection output** and **Post-remediation detection output** columns, or the log in `LogDir` on the device.

The detection script runs **exactly the same checks** as the remediation and changes nothing. A device is only reported as *with issues* when the remediation would actually repair something, so you don't get endless remediation loops.

---

## 🧹 Used ViVeTool? Undo it first

Instead of editing the JSON file, some environments disabled the DMA SSO features with **ViVeTool** ([Part 2 on call4cloud.nl](https://call4cloud.nl/fix-continue-to-sign-in-prompt-dma-sso-compliance/)). Those feature overrides **stay in place** after a device moves to a supported build. Remove them on every device that gets the `AutoAcceptSsoPermission` key, so Windows is back to its default behaviour and the supported policy is in control.

```mermaid
flowchart LR
    A{"Build supports<br/>AutoAcceptSsoPermission?"} -- No --> K["Keep ViVeTool<br/>workaround"]
    A -- Yes --> Q{"ViVeTool override<br/>still present?"}
    Q -- No --> N(["✅ Nothing to do<br/>exit 0, no log"])
    Q -- Yes --> R["ViVeTool /reset<br/>per feature ID"]
    R --> V{"Override gone?"}
    V -- Yes --> OK(["✅ exit 0<br/>reboot needed"])
    V -- No --> ERR(["❌ exit 1"])
    classDef check fill:#1e3a8a,stroke:#93c5fd,color:#ffffff
    classDef action fill:#6d28d9,stroke:#c4b5fd,color:#ffffff
    classDef keep fill:#334155,stroke:#94a3b8,color:#ffffff
    classDef ok fill:#15803d,stroke:#86efac,color:#ffffff
    classDef err fill:#b91c1c,stroke:#fca5a5,color:#ffffff
    class A,Q,V check
    class R action
    class K keep
    class N,OK ok
    class ERR err
```

[`Reset-ViVeToolSsoFeatures.ps1`](Reset-ViVeToolSsoFeatures.ps1) resets these feature IDs, but only the ones that still have an override:

| Feature ID | Name |
|---|---|
| `47557358` | AccountAndRegionalPolicyEnforcement |
| `44755022` | DMA_Consent_Consumer |
| `45833058` | DMASSOCompliance |

> [!NOTE]
> These are the IDs our ViVeTool package disabled. If you disabled other IDs (for example `44353396` or `45317806` from the call4cloud article), add them to `$featureIds` at the top of the script.

> [!IMPORTANT]
> The reset only takes effect after a **reboot**.

**🟣 Recast Application Workspace**

| Field | Value |
|---|---|
| Action | **Run uploaded script** with `Reset-ViVeToolSsoFeatures.ps1` |
| Script engine | Windows PowerShell |
| Arguments | `-LogDir "${KlantDir}\Logs"` (log file: `ViVeToolSsoReset.log`) |
| Engine arguments | `-NoProfile -ExecutionPolicy Bypass` |
| Context | **Device** (runs as SYSTEM) |
| Success return codes | `0` |
| Filter | The **same build filter** you use for the `AutoAcceptSsoPermission` key (24H2/25H2 build `.8875` or later) |

**🔵 Intune**

Upload it as a **platform script** (Devices → Scripts and remediations → Platform scripts): *logged-on credentials* **No**, *64-bit PowerShell* **Yes**. Without parameters it writes to the script output only. Assign it to the same devices as the `AutoAcceptSsoPermission` key.

> [!TIP]
> ViVeTool is expected in `C:\Program Files\ViVeTool`. Use `-ViVeToolPath` for another location. If ViVeTool is not on the device, the script does nothing.

---

## 📚 Reference

<details>
<summary><b>Parameters</b></summary>
<br>

| Parameter | Recast script | Intune scripts | Description |
|---|---|---|---|
| `-LogDir` | argument | CONFIGURATION | Folder where the script logs (`RegionPolicyPatch.log`). Without a usable value: output only. |
| `-PatchLog` | argument | CONFIGURATION | Patch log file(s) or folder(s) to check, separated by `;`. Empty = `<LogDir>\RegionPolicyPatch.log` + `C:\ProgramData\RegionPolicyPatch\Logs\RegionPolicyPatch.log`. |
| `-RemoveBackup` | optional switch | optional switch | Deletes the `.bak` after a successful restore. |
| `-WindowsDir`, `-TestMode` | testing only | testing only | Run against a copied Windows folder without changing permissions or running DISM/SFC. |

</details>

<details>
<summary><b>Exit codes</b></summary>
<br>

| Script | `0` | `1` |
|---|---|---|
| `Restore-RegionPolicy.ps1` / `Remediate-RegionPolicy.ps1` | Restored, or nothing needed | Error, or restore / permissions failed (see log) |
| `Detect-RegionPolicy.ps1` | Compliant: nothing to repair | Repair needed (or the state could not be determined) |
| `Reset-ViVeToolSsoFeatures.ps1` | Overrides removed (reboot needed), or nothing to reset | Error, or an override is still present (see log) |

</details>

<details>
<summary><b>Log patterns that count as "changed"</b></summary>
<br>

Lines written by the known versions of the patch script when they modified the file:

```text
Removing from disabled list | removed and file saved | removed from disabled list | Removed all regions | File saved.
```

</details>

<details>
<summary><b>Example log</b></summary>
<br>

```text
[2026-12-16 10:49:19Z] Starting restore. Patch log reports change(s) for region(s): NL
[2026-12-16 10:49:19Z] C:\Windows\System32\IntegratedServicesRegionPolicySet.json: repair needed - region(s) removed from 'Automatic app sign-in': NL
[2026-12-16 10:49:19Z] Restored from [windows] C:\Windows\SysWOW64\IntegratedServicesRegionPolicySet.json
[2026-12-16 10:49:19Z] Original permissions restored (owner TrustedInstaller, protected DACL).
[2026-12-16 10:49:19Z] Restore finished successfully.
```

</details>

<details>
<summary><b>Known limitations</b></summary>
<br>

- The original permissions are those of **Windows 11 25H2**. On other builds the script reports a difference in the log instead of silently accepting it.
- If a Windows update ever changed **only** the `Automatic app sign-in` list, an older `.bak` would look like the same build.
- The DISM fallback needs access to Windows Update (or a configured repair source) and can take a long time.
- Requires SYSTEM context. Running as a normal administrator is not enough to restore the TrustedInstaller ownership reliably.

</details>

---

## 🔗 Credits & further reading

All research into the prompt and the JSON file is by **Rudy Ooms** ([call4cloud.nl](https://call4cloud.nl)):

- [Part 1: The "Continue to Sign in Prompt" That breaks the SSO](https://call4cloud.nl/continue-to-sign-in-prompt-sso-dma/)
- [Part 2: Disable the DMA SSO Compliance](https://call4cloud.nl/fix-continue-to-sign-in-prompt-dma-sso-compliance/)
- [AutoAcceptSsoPermission: The Continue to Sign In Prompt Fix](https://call4cloud.nl/continue-to-sign-in-prompt-autoacceptssopermission/)

## 📄 License

[MIT](LICENSE). Provided as-is, without warranty. Test on a pilot group before broad deployment.
