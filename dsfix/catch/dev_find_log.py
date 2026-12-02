import paramiko

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=60):
    si, so, se = c.exec_command(cmd, timeout=t)
    return so.read().decode("utf-8", "replace"), se.read().decode("utf-8", "replace")

JB = "/var/containers/Bundle/Application/.jbroot-B10876ADD7E26D3A"

for cmd in [
    "ls -l %s/var/mobile/Library/StageFix/ 2>&1" % JB,
    "ls -l %s/tmp/dscatch.log 2>&1" % JB,
    "ls -l %s/var/mobile/Library/Preferences/dscatch.log 2>&1" % JB,
    "ls -ld %s/var/mobile/Library/Caches 2>&1" % JB,
    "ls -l /var/mobile/Library/Caches/*.log 2>&1 | head -20",
    "ls -l /var/mobile/Documents/aiassist/ 2>&1 | head",
]:
    out, err = run(cmd)
    print("###", cmd)
    print(out.strip()[:1500] or err.strip()[:600])
    print()
c.close()
