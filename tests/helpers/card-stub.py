"""Turn the ed25519 private key file of gpg-agent named in argv[1] into the stub of a key on a smartcard."""
import re
import sys

path = sys.argv[1]
with open(path, "rb") as file:
    text = file.read()
point = re.sub(rb"\s", b"", re.search(rb"\(q\s+#([0-9A-F\s]+)#\)", text).group(1))
with open(path, "wb") as file:
    file.write(
        b"Key: (shadowed-private-key (ecc (curve Ed25519)(flags eddsa)(q #" + point + b"#)"
        b"(shadowed t1-v1 (#D2760001240103040006123456780000# OPENPGP.1))))\n"
    )
