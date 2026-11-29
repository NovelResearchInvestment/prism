# Opens a utun, prints its name, then logs every IPv4 packet it receives
# ("<dst> <proto>") to the file given as argv[1].
import fcntl, socket, struct, sys

CTLIOCGINFO = 0xC0644E03
UTUN_OPT_IFNAME = 2

s = socket.socket(socket.AF_SYSTEM, socket.SOCK_DGRAM, socket.SYSPROTO_CONTROL)
info = fcntl.ioctl(s, CTLIOCGINFO, struct.pack("I96s", 0, b"com.apple.net.utun_control"))
s.connect((struct.unpack("I96s", info)[0], 0))
print(s.getsockopt(socket.SYSPROTO_CONTROL, UTUN_OPT_IFNAME, 16).split(b"\0")[0].decode(), flush=True)

with open(sys.argv[1], "a", buffering=1) as log:
    while True:
        p = s.recv(4096)[4:]  # 4-byte address family header
        if len(p) >= 20 and p[0] >> 4 == 4:
            log.write(f"{socket.inet_ntoa(p[16:20])} {p[9]}\n")
