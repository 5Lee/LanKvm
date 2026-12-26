LanKvm - Windows receiver
=========================

WHAT THIS IS

  Lets your Mac use one keyboard and mouse to control this PC, when the two
  are on the same network. Your Windows monitor stays right where it is.
  LanKvm passes keyboard, mouse, clipboard and optional microphone audio. No video.


MICROPHONE SHARING (1.5.1)

  Use BlackHole 2ch on Mac and VB-CABLE on Windows. Turn on sharing from
  the Mac menu. If asked, match the displayed code on both computers.
  On Windows choose CABLE Output as the microphone in the target app.
  On Mac choose BlackHole 2ch. Apps pinned to the physical mic bypass mute.
  Ctrl+Option+Command+M selects the other side in manual mode.
  Ctrl+Option+Command+Period mutes or unmutes both virtual inputs.
  On Mac, once sharing works, enable automatic resume in the microphone menu
  and enable launch at login. Keep the Windows receiver enabled at login.
  Resume uses the same paired receiver, physical microphone, route and mute.
  Stopping sharing on Mac cancels automatic resume. Blocking reception on
  Windows persists across restarts and leaves the keyboard connection up.
  Allow reception again to let the Mac reconnect.
  On-demand activation is optional on the Mac and requires both apps at
  version 1.5.0 or newer. Keep CABLE Output selected in the recording app. When a
  recording app opens a selected virtual input, wait for the meter to move
  before speaking. After the last app stops, the mic is released in 6 seconds.
  Apps that keep their recording sessions active can keep the mic awake.
  With both ends at 1.5.1, turn on the Guangying hover option under
  on-demand activation on the Mac. Hover over the enabled voice input button
  until the mic is ready, then click to speak. Hover alone only wakes the
  physical microphone, for up to 10 seconds. It never starts a recording.
  The audio stream uses TLS on the existing input port.


START IT

  Once per installation, run install.bat as administrator to configure the private LAN firewall.
  Then double-click run-lankvm.bat normally from Explorer.

  A small window opens showing an address and a token. Keep it open while you
  use the remote control.


CONNECT THE MAC

  In the LanKvm app on the Mac:

    menu bar icon  ->  Settings...  ->  enter the address and token  ->
    Save & Connect

  The address is the IPv4 one, for example 192.168.1.20.
  The port is 7681.


TAKE CONTROL BACK HERE

  Any of these returns you to this PC:

    - Click "Stop LanKvm" in the window
    - Close the window
    - Press Control+Option+Command+K on the Mac keyboard
    - Push the mouse back across the screen edge toward the Mac


THE WINDOW

  Stop LanKvm              stop being controlled and release the ports
  Disable pointer hiding   stop Windows hiding the pointer while typing
  Copy token               copy the token to the clipboard
  Start with Windows       launch LanKvm automatically at login


IF THE MAC CANNOT CONNECT

  Windows Firewall must allow inbound TCP 7681 and 7682.
  Run install.bat as administrator on a trusted private network to add the rule. To add it by hand, in an
  Administrator PowerShell:

    New-NetFirewallRule -DisplayName 'LanKvm' -Direction Inbound ^
      -Protocol TCP -LocalPort 7681,7682 -Action Allow ^
      -Profile Private -RemoteAddress LocalSubnet


COMMAND LINE (OPTIONAL)

  LanKvm.exe [-Port 7681] [-Token YOURTOKEN] [-Headless]

  -Port      change the listening port
  -Token     use a fixed token instead of the generated one
  -Headless  run without the window, for an unattended machine

  The token is remembered in %APPDATA%\LanKvm\token.txt, so a restart keeps
  the same token and the Mac does not need reconfiguring.


IF LanKvm.exe WILL NOT START

  install.bat builds the program from LanKvm.cs and Microphone.cs using the C# compiler that
  ships with Windows. Run it once with an internet connection not required.


SECURITY

  Every request must present the token. The port is opened on the local
  network only. Do not expose port 7681 or 7682 to the public internet.

  LanKvm runs with your user rights, so it cannot operate UAC elevation
  prompts. That is a Windows security boundary, not a bug.
