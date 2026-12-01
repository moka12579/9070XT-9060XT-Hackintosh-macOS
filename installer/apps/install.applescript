-- RDNA4 Install: the one-click installer. Everything privileged runs in n48-install-root.sh through macOS's own password dialog
-- (asked once: the authorization is reused for the later calls in this same run).
on run
	set res to (POSIX path of (path to me)) & "Contents/Resources/Installer/"
	set q to quoted form of res
	-- 1. preflight (no password)
	set preflightText to do shell script "/bin/sh " & q & "n48-preflight.sh 2>&1; echo \"rc=$?\""
	if preflightText contains "rc=1" then
		display dialog "This Mac is not ready yet:" & return & return & preflightText with title "RDNA4 Install" buttons {"Close"} default button 1 with icon stop
		return
	end if
	-- 2. one screen of explanation
	set msg to "The driver for the RX 9070 / 9070 XT / 9060 XT will be installed or updated in place." & return & return & ¬
		"• A first install backs up your original OpenCore settings; later updates keep that uninstall baseline unchanged." & return & ¬
		"• A signing key just for this Mac is created on first install and reused for updates; it never leaves this Mac." & return & ¬
		"• \"RDNA4 Uninstall\" removes the driver and restores the original OpenCore settings." & return & return & ¬
		"macOS will ask for your password once, in its own window."
	set b to button returned of (display dialog msg with title "RDNA4 Install" buttons {"Cancel", "Continue"} default button "Continue" with icon note)
	if b is not "Continue" then return
	-- 3. find the OpenCore EFI (asks only if there are several)
	try
		set found to do shell script "/bin/sh " & q & "n48-install-root.sh find-efi" with administrator privileges with prompt "RDNA4 Install wants to install the driver."
	on error
		return
	end try
	set efis to paragraphs of found
	if (count of efis) is 0 or found is "" then
		display dialog "No EFI partition with OpenCore was found." with title "RDNA4 Install" buttons {"Close"} default button 1 with icon stop
		return
	end if
	if (count of efis) is 1 then
		set efi to item 1 of efis
	else
		set pick to choose from list efis with title "RDNA4 Install" with prompt "More than one OpenCore EFI was found. Choose the one you boot from:"
		if pick is false then return
		set efi to item 1 of pick
	end if
	set AppleScript's text item delimiters to tab
	set mountPoint to text item 2 of efi
	set AppleScript's text item delimiters to ""
	-- 4. show every change before making it (same authorization; changes nothing)
	try
		set plan to do shell script "/bin/sh " & q & "n48-install-root.sh plan " & quoted form of mountPoint & " " & q & " 2>&1" with administrator privileges
	on error errText
		display dialog "The driver cannot be installed or updated safely:" & return & return & errText with title "RDNA4 Install" buttons {"Close"} default button 1 with icon stop
		return
	end try
	if plan contains "Status: already up to date" then
		display dialog "This driver release is already installed. No files were changed." with title "RDNA4 Install" buttons {"Close"} default button 1 with icon note
		return
	end if
	set isUpdate to plan contains "Mode: in-place update"
	if isUpdate then
		set actionName to "Update"
	else
		set actionName to "Install"
	end if
	set b to button returned of (display dialog "Changes that will be made:" & return & return & plan with title "RDNA4 Install" buttons {"Cancel", actionName} default button actionName)
	if b is not actionName then return
	-- 5. install (same authorization)
	try
		set out to do shell script "/bin/sh " & q & "n48-install-root.sh install " & quoted form of mountPoint & " " & q & " 2>&1" with administrator privileges
	on error errText
		display dialog "The installation or update did not complete:" & return & return & errText with title "RDNA4 Install" buttons {"Close"} default button 1 with icon stop
		return
	end try
	if out contains "RDNA4_EXTENSION_APPROVAL_REQUIRED" then
		set r to button returned of (display dialog "Driver update complete." & return & return & "macOS must approve the updated kernel extension. Open Privacy & Security, click \"Allow\", then restart." with title "RDNA4 Install" buttons {"Later", "Open Settings"} default button "Open Settings" with icon note)
		if r is "Open Settings" then do shell script "open 'x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension'"
		set r to button returned of (display dialog "Restart the Mac after macOS has approved the updated extension." with title "RDNA4 Install" buttons {"Later", "Restart"} default button "Restart")
		if r is "Restart" then tell application "System Events" to restart
		return
	else if out contains "already up to date" then
		display dialog "This driver release is already installed. No files were changed." with title "RDNA4 Install" buttons {"Close"} default button 1 with icon note
		return
	else if out contains "update complete" then
		set r to button returned of (display dialog "Driver update complete." & return & return & "Restart the Mac once to load the updated kernel driver." with title "RDNA4 Install" buttons {"Later", "Restart"} default button "Restart" with icon note)
		if r is "Restart" then tell application "System Events" to restart
		return
	end if
	-- 6. the one step macOS keeps for the user: allow the framebuffer kext, then restart
	display dialog "Installation complete." & return & return & "One last step: in the Privacy & Security settings that open now, click \"Allow\" (macOS asks for this only once). Then restart." with title "RDNA4 Install" buttons {"Open Settings"} default button 1 with icon note
	do shell script "open 'x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension'"
	set r to button returned of (display dialog "Restart the Mac after you have clicked Allow." with title "RDNA4 Install" buttons {"Later", "Restart"} default button "Restart")
	if r is "Restart" then tell application "System Events" to restart
end run
