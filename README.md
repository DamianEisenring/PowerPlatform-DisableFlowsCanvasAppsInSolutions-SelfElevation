# Power Platform: Disable Default Solution Creation & Self-Elevation

PowerShell automation for managing **Personal Developer Environments** in Microsoft Power Platform. The repository contains two separate scripts:

- `Set-PersonalEnvironmentAdmin-Parallel.ps1`: Assigns the executing administrator the **System Administrator** role in selected Dataverse environments using self-elevation.
- `Set-PersonalEnvironmentSettings-Parallel.ps1`: Disables the default creation of cloud flows and canvas apps inside Dataverse solutions.

Both operations are independent, so permissions and settings can be managed and verified separately.

> **Important:** The scripts modify administrative permissions and environment settings. Review the target environment group and run in preview mode before using `-Apply`.

## Target settings

| Setting | Target value | Effect |
|---|---|---|
| `enableflowsinsolutionbydefault` | `false` | New cloud flows are no longer created in Dataverse solutions by default. |
| `enablecanvasappsinsolutionsbydefault` | `false` | New canvas apps are no longer created in Dataverse solutions by default. |

Existing flows and canvas apps are not changed by these settings.

## Requirements

- Windows PowerShell 5.1
- Microsoft Power Platform CLI (`pac`) installed and available in `PATH`
- An account with the required administrative privileges, such as **Global Administrator**, **Power Platform Administrator**, or **Dynamics 365 Administrator**
- Access to the relevant Power Platform environments

Check the CLI installation:

```powershell
pac --version
```

Version used during development: **2.14.1**.

Authenticate:

```powershell
pac auth create
pac auth list
pac env list
```

## Scope and configuration

The scripts are designed to process only environments that match **all** of the following criteria:

- Membership in the explicitly configured **environment group**, identified by `environmentGroupId`
- Environment type: **Developer**
- Environment status: **Enabled**

Development, test, production and other environments outside the selected group are excluded, as are environments without a matching group assignment.

**Before running:** Configure or verify the intended environment group ID in each script. Do not reuse an example group ID without checking that it belongs to your tenant.

List available groups:

```powershell
pac environment-management list-environment-groups
```

## Features

Both scripts support:

- Automatic discovery and filtering of target environments
- Preview mode without changes (default)
- Explicit execution with `-Apply`
- Parallel processing with `-ThrottleLimit`
- CSV reporting
- Resuming interrupted runs with `-ResumeFrom`

## 1. Self-Elevation

Script: `Set-PersonalEnvironmentAdmin-Parallel.ps1`

The script discovers matching environments and uses the following PAC command for each target:

```powershell
pac admin self-elevate --environment $url
```

### Preview

```powershell
.\Set-PersonalEnvironmentAdmin-Parallel.ps1
```

Lists target environments and planned operations without assigning roles. **Preview mode does not verify whether the System Administrator role is already assigned.**

### Apply

```powershell
.\Set-PersonalEnvironmentAdmin-Parallel.ps1 -Apply
```

The full environment group ID must be confirmed before execution.

### Parallel execution

```powershell
.\Set-PersonalEnvironmentAdmin-Parallel.ps1 -Apply -ThrottleLimit 3
```

Start with three concurrent jobs to reduce the risk of API throttling. If appropriate, increase to five:

```powershell
.\Set-PersonalEnvironmentAdmin-Parallel.ps1 -Apply -ThrottleLimit 5
```

### CSV report

Example filename: `PersonalEnvironmentAdmin-20261209-103000.csv`

| Field | Description |
|---|---|
| `GroupId` | Target environment group |
| `EnvironmentId` | Environment identifier |
| `EnvironmentName` | Display name |
| `Url` | Dataverse URL |
| `Status` | Operation result |
| `Attempts` | Number of attempts |
| `Seconds` | Execution duration |
| `Details` | Additional information or errors |

## 2. Disable Default Solution Creation

Script: `Set-PersonalEnvironmentSettings-Parallel.ps1`

The script reads the two settings, determines whether changes are required and, in apply mode, updates only settings that are currently enabled. It then reads the values again to verify the changes.

### Preview

```powershell
.\Set-PersonalEnvironmentSettings-Parallel.ps1
```

Discovers environments, checks current values and reports planned changes without modifying settings.

### Apply

```powershell
.\Set-PersonalEnvironmentSettings-Parallel.ps1 -Apply
```

Already-disabled settings are skipped.

### Parallel execution

```powershell
.\Set-PersonalEnvironmentSettings-Parallel.ps1 -Apply -ThrottleLimit 3
```

Optionally increase the limit:

```powershell
.\Set-PersonalEnvironmentSettings-Parallel.ps1 -Apply -ThrottleLimit 5
```

### Underlying PAC commands

```powershell
pac env update-settings --environment $url --name "enableflowsinsolutionbydefault" --value false
pac env update-settings --environment $url --name "enablecanvasappsinsolutionsbydefault" --value false
```

An operation is reported as successfully changed only after the resulting value has been verified.

### CSV report

Example filename: `PersonalEnvironmentSettings-20261209-103000.csv`

| Field | Description |
|---|---|
| `EnvironmentId` | Environment identifier |
| `EnvironmentName` | Display name |
| `Setting` | Setting name |
| `Before` | Original value |
| `After` | Target/resulting value |
| `Status` | Operation result |
| `Seconds` | Execution duration |
| `Error` | Error details |

Possible statuses include `Bereits deaktiviert`, `Wuerde deaktiviert`, `Deaktiviert und verifiziert` and `FEHLER`. The CSV report is updated after each completed setting operation.

## 3. Resume after interruption

Use the existing CSV report to avoid repeating successfully completed work after a network interruption or aborted run.

### Resume Self-Elevation

```powershell
.\Set-PersonalEnvironmentAdmin-Parallel.ps1 `
    -Apply `
    -ThrottleLimit 3 `
    -ResumeFrom ".\PersonalEnvironmentAdmin-20261209-103000.csv"
```

Environments already recorded as successful are skipped. If a process stopped before its report entry was written, a completed operation may not appear in the CSV.

### Resume Settings Changes

```powershell
.\Set-PersonalEnvironmentSettings-Parallel.ps1 `
    -Apply `
    -ThrottleLimit 3 `
    -ResumeFrom ".\PersonalEnvironmentSettings-20261209-103000.csv"
```

Resume works **per setting**: for example, a successfully disabled cloud-flow setting is skipped while a failed canvas-app setting is checked and retried.

## 4. Troubleshooting

### Insufficient permissions

If a settings operation reports `FEHLER`, verify that the account has the necessary Dataverse permissions. If authorised, perform self-elevation for the affected environment:

```powershell
pac admin self-elevate --environment "https://YOUR-ORG.crm.dynamics.com/"
```

### Network interruption

1. Restore connectivity.
2. Verify the active PAC authentication profile with `pac auth list`.
3. Review the latest CSV report.
4. Restart with `-ResumeFrom` if appropriate.

### PAC CLI not found

Verify installation and `PATH`:

```powershell
pac --version
```

### No target environments found

Check the configured group ID, permissions, environment status and type, and PAC query results:

```powershell
pac environment-management list-environment-groups
```

### Find errors in a CSV report

```powershell
Import-Csv ".\PersonalEnvironmentSettings-REPORT.csv" -Delimiter ";" |
    Where-Object { $_.Status -eq "FEHLER" } |
    Format-Table EnvironmentName, Setting, Error -AutoSize
```

## 5. Security and publishing notes

- Keep tenant-specific group IDs, environment URLs, account names, tokens and exported reports out of the public repository.
- Inspect both scripts for hard-coded identifiers and credentials before publishing.
- Prefer configurable parameters or local configuration for environment-specific values.
- Review CSV reports before sharing; they may contain internal environment identifiers and URLs.
- Always verify the target group in preview mode before applying changes.

Suggested `.gitignore` entries:

```gitignore
*.csv
.env
*.local.json
```

## References

- [Microsoft Power Platform CLI documentation](https://learn.microsoft.com/power-platform/developer/cli/introduction)
- [Power Platform CLI admin commands](https://learn.microsoft.com/power-platform/developer/cli/reference/admin)
- [Power Platform CLI environment commands](https://learn.microsoft.com/power-platform/developer/cli/reference/env)
