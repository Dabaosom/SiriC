import paramiko

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=60):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    return so.channel.recv_exit_status(), out, err

for cmd in [
    "echo 123 | sudo -S ps eww -p `pgrep -x SpringBoard` 2>&1 | head -c 3000",
    "echo ---; echo 123 | sudo -S ls -l /var/jb/usr/lib/TweakInject/ 2>&1",
    "echo ---; ls -la /var/mobile/Library/StageFix 2>&1",
    "echo ---; ls -l /var/jb/Library/MobileSubstrate/DynamicLibraries 2>&1 | head -20",
]:
    rc, out, err = run(cmd)
    print("###", cmd[:60])
    print(out.strip()[:3000])
    if err.strip():
        print("[stderr]", err.strip()[:500])
    print()
c.close()
