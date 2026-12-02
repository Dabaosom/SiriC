import paramiko, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=90):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    return so.channel.recv_exit_status(), out, err

print(run("echo 123 | sudo -S sbreload 2>&1")[1])
time.sleep(18)

print("=== springboard ===")
print(run("launchctl list | grep -i springboard")[1])

print("=== log files ===")
for p in ["/var/mobile/Library/StageFix/dscatch.log",
          "/var/mobile/Library/Preferences/dscatch.log",
          "/tmp/dscatch.log"]:
    rc, out, err = run("ls -l %s 2>&1; echo '---'" % p)
    print(out.strip())
c.close()
