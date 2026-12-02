import paramiko

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=60):
    si, so, se = c.exec_command(cmd, timeout=t)
    return so.read().decode("utf-8", "replace"), se.read().decode("utf-8", "replace")

for cmd in [
    "cat /var/jb/usr/lib/TweakInject/SiriBridge.plist; echo '---'",
    "cat /var/jb/usr/lib/TweakInject/0DSStage.plist; echo '---'",
    "cat /var/jb/usr/lib/TweakInject/DSCatch.plist; echo '---'",
    "ls -l /var/mobile/Documents/aiassist/text.log /var/mobile/Documents/aiassist/sb.log 2>&1",
    "tail -c 600 /var/mobile/Documents/aiassist/text.log 2>&1",
    "date; echo ---; echo 123 | sudo -S launchctl list 2>/dev/null | grep -i springboard",
]:
    out, err = run(cmd)
    print("###", cmd)
    print(out.strip()[:1200] or err.strip()[:400])
    print()
c.close()
