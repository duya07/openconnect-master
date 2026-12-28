"""原始 SOCKS5 客户端：用户名密码按字节原样发送（curl 会先做 URL 解码，测不出差别）。
用法：socks_raw.py 端口 用户 密码 目标主机；成功打印 HTTP 正文，认证被拒退出码 3"""
import socket
import sys

port, user, pw, host = int(sys.argv[1]), sys.argv[2].encode(), sys.argv[3].encode(), sys.argv[4].encode()
s = socket.create_connection(("127.0.0.1", port), 8)
s.settimeout(8)
s.sendall(b"\x05\x01\x02")
r = s.recv(2)
if r != b"\x05\x02":
    sys.exit(f"不接受密码认证：{r!r}")
s.sendall(b"\x01" + bytes([len(user)]) + user + bytes([len(pw)]) + pw)
r = s.recv(2)
if r[1:] != b"\x00":
    print("认证被拒", file=sys.stderr)
    sys.exit(3)
s.sendall(b"\x05\x01\x00\x03" + bytes([len(host)]) + host + (80).to_bytes(2, "big"))
r = s.recv(64)
if r[1] != 0:
    sys.exit(f"连接目标失败：{r!r}")
s.sendall(b"GET / HTTP/1.1\r\nHost: " + host + b"\r\nConnection: close\r\n\r\n")
d = b""
while c := s.recv(4096):
    d += c
print(d.split(b"\r\n\r\n", 1)[1].decode())
