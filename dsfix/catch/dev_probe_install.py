import paramiko, sys, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"

def conn():
    last = None
    for i in range(4):
        try:
            c = paramiko.SSHClient()
            c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            c.connect(HOST, port=PORT, username=USER, password=PWD,
                      look_for_keys=False, allow_agent=False, timeout=10)
            return c
        except Exception as e:
            last = e
            time.sleep(2)
    raise last

def run(c, cmd, t=60):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    rc = so.channel.recv_exit_status()
    return rc, out, err

c = conn()
for cmd in ["whoami", "id", "command -v sudo; echo ---", "ls -ld /var/jb; echo ---",
            "dpkg -l | grep -Ei 'stageduo|dsstage|dscatch'"]:
    rc, out, err = run(c, cmd)
    print("### ", cmd)
    print(out.strip())
    print("[err]", err.strip()[:300], "[rc]", rc)
    print()
c.close()
