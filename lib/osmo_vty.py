#!/usr/bin/env python3
"""Minimal Osmocom VTY client and HLR subscriber provisioning tool.

Usage:
  osmo_vty.py --port 4245 [--allow-errors] -- "show ns" "show bssgp"
  osmo_vty.py provision --port 4258 --csv /etc/osmolab/subscribers.csv

Exit codes: 0 ok, 2 a command returned a VTY error ('%' line),
            3 connection/protocol error, 4 invalid input.
"""
import argparse
import csv
import re
import socket
import sys
import time

IAC, SB, SE = 255, 250, 240
PROMPT_RE = re.compile(r"(?:^|\n)([A-Za-z0-9_.\-]+(?:\([^)\n]*\))?[>#]) $")


def strip_telnet(data: bytes) -> bytes:
    out = bytearray()
    i, n = 0, len(data)
    while i < n:
        b = data[i]
        if b == IAC and i + 1 < n:
            c = data[i + 1]
            if c == IAC:
                out.append(IAC)
                i += 2
            elif c == SB:
                j = data.find(bytes([IAC, SE]), i + 2)
                i = n if j < 0 else j + 2
            elif c in (251, 252, 253, 254):
                i += 3
            else:
                i += 2
            continue
        out.append(b)
        i += 1
    return bytes(out)


class VtyError(Exception):
    pass


class Vty:
    def __init__(self, port, host="127.0.0.1", timeout=8.0):
        self.timeout = timeout
        try:
            self.sock = socket.create_connection((host, port), timeout=timeout)
        except OSError as e:
            raise VtyError(f"cannot connect to VTY {host}:{port}: {e}") from e
        self.raw = b""
        self._read_until_prompt()

    def _read_until_prompt(self) -> str:
        deadline = time.monotonic() + self.timeout
        while True:
            text = strip_telnet(self.raw).decode("utf-8", "replace").replace("\r", "")
            m = PROMPT_RE.search(text)
            if m and m.end() == len(text):
                self.raw = b""
                self.prompt = m.group(1)
                return text[: m.start()]
            if time.monotonic() > deadline:
                raise VtyError("timeout waiting for VTY prompt; got: " + text[-300:])
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout as e:
                raise VtyError("timeout reading VTY") from e
            if not chunk:
                raise VtyError("VTY connection closed by peer")
            self.raw += chunk

    def cmd(self, command: str) -> str:
        self.sock.sendall(command.encode() + b"\n")
        out = self._read_until_prompt().lstrip("\n")
        lines = out.split("\n")
        if lines and lines[0].strip() == command.strip():
            lines = lines[1:]  # drop echoed command
        return "\n".join(lines).strip("\n")

    def enable(self):
        if not self.prompt.endswith("#"):
            self.cmd("enable")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def has_error(output: str) -> bool:
    return any(line.lstrip().startswith("%") for line in output.split("\n"))


def run_commands(args) -> int:
    try:
        v = Vty(args.port)
        v.enable()
        rc = 0
        for c in args.commands:
            out = v.cmd(c)
            print(out)
            if has_error(out) and not args.allow_errors:
                print(f"VTY error for command: {c}", file=sys.stderr)
                rc = 2
        v.close()
        return rc
    except VtyError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 3


HEX32 = re.compile(r"^[0-9a-fA-F]{32}$")
ALGOS_2G = {"comp128v1", "comp128v2", "comp128v3"}


def parse_csv(path):
    subs = []
    with open(path, newline="") as f:
        rows = [r for r in f if r.strip() and not r.lstrip().startswith("#")]
    reader = csv.DictReader(rows)
    need = {"imsi", "msisdn", "algo", "ki", "opc"}
    if reader.fieldnames is None or not need.issubset({h.strip() for h in reader.fieldnames}):
        raise ValueError(f"{path}: header must be: imsi,msisdn,algo,ki,opc")
    seen = set()
    for n, row in enumerate(reader, start=2):
        r = {k.strip(): (v or "").strip() for k, v in row.items() if k}
        imsi, msisdn, algo, ki, opc = r["imsi"], r["msisdn"], r["algo"].lower(), r["ki"], r["opc"]
        where = f"{path} entry {n - 1} (IMSI {imsi})"
        if not re.fullmatch(r"\d{6,15}", imsi):
            raise ValueError(f"{where}: IMSI must be 6-15 digits")
        if imsi in seen:
            raise ValueError(f"{where}: duplicate IMSI")
        seen.add(imsi)
        if not re.fullmatch(r"\d{1,15}", msisdn):
            raise ValueError(f"{where}: MSISDN must be 1-15 digits")
        if not HEX32.match(ki):
            raise ValueError(f"{where}: ki/K must be 32 hex digits")
        if algo == "milenage":
            if not HEX32.match(opc):
                raise ValueError(f"{where}: milenage needs a 32-hex-digit OPc")
        elif algo in ALGOS_2G:
            if opc:
                raise ValueError(f"{where}: opc must be empty for {algo}")
        else:
            raise ValueError(f"{where}: algo must be one of {sorted(ALGOS_2G | {'milenage'})}")
        subs.append((imsi, msisdn, algo, ki, opc))
    return subs


def provision(args) -> int:
    try:
        subs = parse_csv(args.csv)
    except (OSError, ValueError) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 4
    if not subs:
        print("No subscribers defined in", args.csv)
        return 0
    try:
        v = Vty(args.port)
        v.enable()
        failures = 0
        for imsi, msisdn, algo, ki, opc in subs:
            cmds = []
            if has_error(v.cmd(f"subscriber imsi {imsi} show")):
                cmds.append(f"subscriber imsi {imsi} create")
            cmds.append(f"subscriber imsi {imsi} update msisdn {msisdn}")
            if algo == "milenage":
                cmds.append(f"subscriber imsi {imsi} update aud2g none")
                cmds.append(f"subscriber imsi {imsi} update aud3g milenage k {ki} opc {opc}")
            else:
                cmds.append(f"subscriber imsi {imsi} update aud3g none")
                cmds.append(f"subscriber imsi {imsi} update aud2g {algo} ki {ki}")
            ok = True
            for c in cmds:
                out = v.cmd(c)
                if has_error(out):
                    ok = False
                    print(f"FAILED: {c.replace(ki, '<key>')}\n  {out}", file=sys.stderr)
                    break
            print(f"{'OK  ' if ok else 'FAIL'} IMSI {imsi} MSISDN {msisdn} ({algo})")
            failures += 0 if ok else 1
        v.close()
        return 2 if failures else 0
    except VtyError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 3


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "provision":
        p = argparse.ArgumentParser(prog="osmo_vty.py provision")
        p.add_argument("provision")
        p.add_argument("--port", type=int, default=4258)
        p.add_argument("--csv", required=True)
        return provision(p.parse_args())
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--allow-errors", action="store_true")
    p.add_argument("commands", nargs="+")
    return run_commands(p.parse_args())


if __name__ == "__main__":
    sys.exit(main())
