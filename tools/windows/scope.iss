; SPDX-License-Identifier: MIT

[Setup]
AppId={{A4A479DF-8C4E-4D61-A53A-07056516193D}
AppName=EES331 示波器
AppVersion={#AppVersion}
AppPublisher=EES331 项目
DefaultDirName={localappdata}\Programs\EES331 Scope
DefaultGroupName=EES331 示波器
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64os
MinVersion=10.0.17763
UninstallDisplayIcon={app}\EES331-Scope.exe
SetupIconFile=ees331.ico
OutputDir={#ReleaseDir}
OutputBaseFilename=EES331-Scope-Setup-{#AppVersion}-x64
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
RestartApplications=no
VersionInfoVersion={#AppVersion}.0

[Languages]
Name: "zhcn"; MessagesFile: "{#ChineseMessages}"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
zhcn.DesktopIcon=创建桌面快捷方式
zhcn.Guide=使用指南
zhcn.Launch=启动 EES331 示波器
en.DesktopIcon=Create a desktop shortcut
en.Guide=User Guide
en.Launch=Launch EES331 Scope

[Tasks]
Name: "desktopicon"; Description: "{cm:DesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#AppDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\EES331 示波器"; Filename: "{app}\EES331-Scope.exe"; WorkingDir: "{app}"
Name: "{group}\{cm:Guide}"; Filename: "{app}\UserGuide.txt"
Name: "{userdesktop}\EES331 示波器"; Filename: "{app}\EES331-Scope.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\EES331-Scope.exe"; Description: "{cm:Launch}"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent
