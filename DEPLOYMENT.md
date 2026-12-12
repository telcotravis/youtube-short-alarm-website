# Publish the Shorts Alarm website

1. Push the website changes to `main` on GitHub.
2. In [InterServer Plesk](https://plesk7900.is.cc:8443/smb/web/overview/id/1270/type/domain), open **Git** for `ytshortsalarm.kardsen.com`.
3. Click **Pull now**. Once it finishes, click **Deploy now** and wait for the deployment to finish.

Plesk exports `main` to the private `ytshortsalarm-deploy-source` directory. The manual deployment action runs `powershell.exe -NoProfile -NonInteractive -File .\deploy-plesk.ps1` from that directory.

The script builds the Windows release before taking the site briefly offline. It preserves `App_Data`, IIS settings, `appsettings*.json`, and logs. It checks the homepage after publishing and restores the prior files if the update fails. If recovery also fails, Plesk reports the path to the private recovery files.

The script pins the self-contained runtime to .NET 9.0.23 because the hosting SDK defaults to an older patch. Update this pin when the project changes its target framework.
