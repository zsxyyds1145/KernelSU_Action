#!/usr/bin/env python3
"""Install experimental NXP PN81A/PN8XT eSE support into the Axon 9 Pro kernel.

This is applied from scripts/patches.sh during a GitHub Actions build of the
akershus kernel profile.  It is intentionally anchor-based and idempotent so a
build fails loudly if the upstream kernel tree changes shape.
"""
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
KERNEL_DIR = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path.cwd()

KCONFIG_SYMBOL = """config NFC_NQ_PN81A
\ttristate "NFC eSE driver for NXP PN81A/PN8XT using NFC_NQ"
\tdepends on I2C
\tdepends on SPI
\tdepends on NFC_NQ
\thelp
\t  This enables the SPI driver for the NXP PN81A/PN8XT embedded
\t  secure element using the NFC_NQ driver to control eSE power.
\t  The driver registers the SPI node as /dev/p73 for the NXP
\t  secure element HAL.
"""

ESE_MAKEFILE = """#
# Makefile for NXP PN81A/PN8XT eSE SPI driver
#

obj-$(CONFIG_NFC_NQ_PN81A) += pn81a.o
"""


def log(msg):
    print(f"[akershus-ese] {msg}", flush=True)


def read(path):
    if not path.is_file():
        raise SystemExit(f"[akershus-ese] missing expected kernel file: {path}")
    return path.read_text()


def write(path, text):
    path.write_text(text)


def main():
    if not (KERNEL_DIR / "Makefile").is_file() or not (KERNEL_DIR / "drivers/nfc").is_dir():
        raise SystemExit(f"[akershus-ese] KERNEL_DIR does not look like the kernel tree: {KERNEL_DIR}")

    srcdir = KERNEL_DIR / "drivers/nfc/ese"
    srcdir.mkdir(parents=True, exist_ok=True)

    # 1. Driver source and its Kbuild fragment.
    shutil.copyfile(HERE / "pn81a.c", srcdir / "pn81a.c")
    write(srcdir / "Makefile", ESE_MAKEFILE)
    log("installed drivers/nfc/ese/pn81a.c and ese/Makefile")

    # 2. Kconfig symbol, next to the NFC_NQ symbol at the end of drivers/nfc/Kconfig.
    kconfig = KERNEL_DIR / "drivers/nfc/Kconfig"
    s = read(kconfig)
    if "config NFC_NQ_PN81A" not in s:
        s = s.rstrip() + "\n\n" + KCONFIG_SYMBOL
        write(kconfig, s)
        log("added NFC_NQ_PN81A to drivers/nfc/Kconfig")
    else:
        log("NFC_NQ_PN81A already in drivers/nfc/Kconfig")

    # 3. Hook the ese/ directory into the NFC Makefile.
    nfc_makefile = KERNEL_DIR / "drivers/nfc/Makefile"
    s = read(nfc_makefile)
    if "CONFIG_NFC_NQ_PN81A" not in s:
        if not s.endswith("\n"):
            s += "\n"
        s += "obj-$(CONFIG_NFC_NQ_PN81A)\t+= ese/\n"
        write(nfc_makefile, s)
        log("added ese/ to drivers/nfc/Makefile")
    else:
        log("ese/ already in drivers/nfc/Makefile")

    # 4. Export nqx_ese_pwr() from the ZTE nq-nci driver.  The CAF PN81A driver
    #    only needs a forward declaration of struct nqx_dev plus the function.
    nq_header = KERNEL_DIR / "drivers/nfc/nq-nci.h"
    s = read(nq_header)
    if "int nqx_ese_pwr" not in s:
        idx = s.rfind("#endif")
        if idx < 0:
            raise SystemExit("[akershus-ese] no #endif in drivers/nfc/nq-nci.h")
        decl = (
            "\nstruct nqx_dev;\n\n"
            "int nqx_ese_pwr(struct nqx_dev *nqx_dev, unsigned long int arg);\n\n"
        )
        s = s[:idx] + decl + s[idx:]
        write(nq_header, s)
        log("declared nqx_ese_pwr() in drivers/nfc/nq-nci.h")
    else:
        log("nqx_ese_pwr() already declared in drivers/nfc/nq-nci.h")

    nq_source = KERNEL_DIR / "drivers/nfc/nq-nci.c"
    s = read(nq_source)
    static_def = "static int nqx_ese_pwr(struct nqx_dev *nqx_dev, unsigned long int arg)"
    public_def = "int nqx_ese_pwr(struct nqx_dev *nqx_dev, unsigned long int arg)"
    if static_def in s:
        if s.count(static_def) != 1:
            raise SystemExit("[akershus-ese] unexpected number of nqx_ese_pwr definitions")
        s = s.replace(static_def, public_def, 1)
        write(nq_source, s)
        log("made nqx_ese_pwr() non-static in drivers/nfc/nq-nci.c")
    elif public_def in s:
        log("nqx_ese_pwr() already non-static in drivers/nfc/nq-nci.c")
    else:
        raise SystemExit("[akershus-ese] nqx_ese_pwr() definition not found in nq-nci.c")

    # 5. Put the eSE node on QUPv3 SE0 (SPI @ 880000, CS0) in the base DTB.
    #
    # The Axon NQ controller is at I2C address 1-0028 and controls eSE power
    # through TLMM GPIO116 (qcom,nq-esepwr in the board overlay).  SDM845
    # designs of this generation (e.g. OnePlus 6/6T) wire the PN8x eSE to
    # qupv3_se0_spi CS0 and reference it as "1-0028"; neither GPIO0..3 nor
    # qupv3_se0_spi is used by the Axon board overlay.  Putting the node in the
    # base DTSI means it ends up in Image.gz-dtb, so flashing the kernel image
    # alone is enough; no dtbo change is required.
    dts = KERNEL_DIR / "arch/arm64/boot/dts/qcom/sdm845-qupv3.dtsi"
    s = read(dts)
    if "nxp,pn81a" not in s:
        anchor = "\tqupv3_se0_spi: spi@880000 {"
        start = s.find(anchor)
        if start < 0:
            raise SystemExit("[akershus-ese] qupv3_se0_spi node not found")
        end = s.find("\n\t};\n", start)
        if end < 0:
            raise SystemExit("[akershus-ese] end of qupv3_se0_spi node not found")
        end += len("\n\t};\n")
        block = s[start:end]
        if 'status = "disabled";' not in block:
            raise SystemExit("[akershus-ese] qupv3_se0_spi is not in the expected disabled state")
        replacement = (
            '\t\tstatus = "okay";\n'
            '\t\tese@0 {\n'
            '\t\t\tcompatible = "nxp,pn81a";\n'
            '\t\t\treg = <0>;\n'
            '\t\t\tspi-max-frequency = <8000000>;\n'
            '\t\t\tnxp,nfcc = "1-0028";\n'
            '\t\t};\n'
        )
        block = block.replace('\t\tstatus = "disabled";\n', replacement, 1)
        s = s[:start] + block + s[end:]
        write(dts, s)
        log("enabled qupv3_se0_spi and added nxp,pn81a eSE node in sdm845-qupv3.dtsi")
    else:
        log("nxp,pn81a eSE node already present in sdm845-qupv3.dtsi")

    # 6. Final sanity checks.
    checks = [
        (KERNEL_DIR / "drivers/nfc/Kconfig", "config NFC_NQ_PN81A"),
        (KERNEL_DIR / "drivers/nfc/Makefile", "CONFIG_NFC_NQ_PN81A"),
        (KERNEL_DIR / "drivers/nfc/nq-nci.h", "int nqx_ese_pwr"),
        (KERNEL_DIR / "drivers/nfc/nq-nci.c", "int nqx_ese_pwr(struct nqx_dev"),
        (KERNEL_DIR / "arch/arm64/boot/dts/qcom/sdm845-qupv3.dtsi", 'nxp,nfcc = "1-0028"'),
    ]
    for path, needle in checks:
        if needle not in read(path):
            raise SystemExit(f"[akershus-ese] verification failed: {needle!r} not in {path}")
    log("kernel tree patched successfully")


if __name__ == "__main__":
    main()
