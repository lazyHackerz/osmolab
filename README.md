# osmolab — 2G GSM/GPRS Mobile Network using for USRP B210

`osmolab` is an automated installer and set of operations scripts that stand up a
self-contained 2G **GSM + GPRS** network on a single Ubuntu machine and an Ettus
**USRP B210**, built entirely from the maintained [Osmocom](https://osmocom.org)
stack. It is intended for RF conformance, interoperability and security testing of
cellular devices in a **shielded, authorized laboratory**.

One command installs and integrates the full chain — radio, BTS, BSC, MSC, HLR,
MGW, and the GPRS core (PCU, SGSN, GGSN) — generates all configuration, wires up
systemd, and runs an end-to-end integration test. Start, stop and diagnostic
scripts manage the running network.

> **Authorized testing only.** This software transmits on cellular frequencies.
> Operate it only inside a Faraday-shielded enclosure (or under an appropriate
> licence), on a test PLMN, with test SIMs or devices you are authorized to test.
> See [Legal & safety](#legal--safety).

---

## What it builds

| Layer | Component | Role |
|---|---|---|
| Radio | `osmo-trx-uhd` | SDR transceiver driving the USRP B210 |
| BTS | `osmo-bts-trx` | GSM base transceiver station |
| Packet control | `osmo-pcu` | GPRS packet control unit |
| Access control | `osmo-bsc` | Base station controller |
| Core (CS) | `osmo-msc`, `osmo-hlr`, `osmo-mgw`, `osmo-stp` | Switching, subscriber register, media gateway, SS7/SIGTRAN |
| Core (PS) | `osmo-sgsn`, `osmo-ggsn` | GPRS serving and gateway nodes, with IP egress |

The installer does **not** replace an existing UHD. It detects the UHD your tools
already use and either uses the matching packaged `osmo-trx-uhd` or builds
`osmo-trx` from source against your UHD, so there is never a second `libuhd`.

## Requirements

- Ubuntu **24.04 LTS**, amd64
- Ettus **USRP B210** (USB 3), with a working UHD installation (4.x; tested with 4.6)
- Root (`sudo`) access, and internet access for package installation
- A Faraday-shielded enclosure for any over-the-air testing

## Install

```bash
git clone https://github.com/lazyHackerz/osmolab.git
cd osmolab
# review and edit settings first (see Configuration)
nano lab.conf
sudo ./install.sh
```

The installer runs 14 checked stages: it detects the OS, UHD, GNU Radio and the
B210; flags conflicting packages and ports; adds the Osmocom release feed; installs
the components; generates configuration; integrates everything under systemd; and
finally starts the whole network, runs integration checks, and stops it again.
It is **idempotent** — safe to re-run after editing `lab.conf`.

Options: `--no-rf-test` (test the core without the radio), `--skip-start-test`.

## Usage

```bash
sudo osmolab-start        # bring up the network (RF on), run all integration checks
sudo osmolab-stop         # stop everything, restore host networking and CPU governor
sudo osmolab-diag         # collect a diagnostic bundle + PASS/FAIL health summary
sudo osmolab-diag --capture 60   # also record 60 s of lab traffic (loopback) to a pcap
```

Services are **disabled at boot** — the radio only comes up when you run
`osmolab-start`.

## Configuration

All settings live in `/etc/osmolab/lab.conf` (created from the bundled `lab.conf`
on first install and preserved afterwards). After editing it, re-run `install.sh`
to regenerate the component configs. Key settings:

| Setting | Meaning |
|---|---|
| `LAB_MCC` / `LAB_MNC` | Network identity. **Restricted to test (001) or private (999) MCCs** — real operator codes are rejected. |
| `LAB_BAND` / `LAB_ARFCN` | Band and channel (`GSM850`/`GSM900`/`DCS1800`/`PCS1900`); the ARFCN is validated against the band. |
| `LAB_OPEN_ACCESS` | `0` (default) = only SIMs in `subscribers.csv`, authenticated. `1` = open: any SIM attaches with no authentication/ciphering. See below. |
| `LAB_APN`, `LAB_UE_POOL`, `LAB_NAT` | GPRS APN, device address pool, and whether to NAT device traffic out of the uplink. |
| `LAB_GSMTAP` | Mirror the cell's Um signalling to `127.0.0.1:4729` for Wireshark. |

Authorized test SIMs (with their keys) go in `/etc/osmolab/subscribers.csv`; they
are provisioned into the HLR on every start. The shipped file contains only a
placeholder header — **never commit real SIM data**.

### Access modes

- **Closed (default).** Only SIMs listed in `subscribers.csv` may attach, and they
  authenticate with their keys. Use this whenever you have the device's keys.
- **Open (`LAB_OPEN_ACCESS=1`).** Any SIM attaches with no authentication and no
  ciphering (A5/0); the HLR auto-creates a record per IMSI. Intended for testing a
  device whose SIM keys you do not hold. Because an open cell will attract **any**
  handset in range, run it **only inside the shielded enclosure**.

## Monitoring

```bash
# currently attached SIMs (voice/SMS, then data + assigned IP)
python3 /opt/osmolab/lib/osmo_vty.py --port 4254 -- "show subscriber cache"
python3 /opt/osmolab/lib/osmo_vty.py --port 4245 -- "show mm-context all" "show pdp-context all"

# live signalling on the air interface (GSMTAP)
sudo tshark -i lo -f "udp port 4729"
```

## Legal & safety

Running a cellular network is regulated. Transmitting on GSM frequencies without a
licence, and attaching devices you are not authorized to test, is unlawful in most
jurisdictions. This project is published for legitimate, authorized laboratory use:

- Transmit only inside a Faraday-shielded enclosure, or under a licence/spectrum
  authorization that covers your testing.
- The installer restricts the network identity to **test (001)** or **private
  (999)** MCCs and refuses real operator codes. Do not modify this to impersonate a
  commercial operator.
- Use only test SIMs/devices you own or are explicitly authorized to test. Do not
  use this to attach, intercept or interfere with third-party subscribers.

You are responsible for operating this within the law and your authorizations.

## License

Released under the MIT License — see [LICENSE](LICENSE). The scripts install the
Osmocom suite from its package feed but do not bundle or modify its source; Osmocom
components are licensed by their respective projects (mostly GPL/AGPL).

## Acknowledgements

Built on the [Osmocom](https://osmocom.org) open-source cellular stack and
[Ettus Research UHD](https://github.com/EttusResearch/uhd). Installer and tooling
developed with AI assistance.
