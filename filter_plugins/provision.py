"""Filters for the cloud-init content (role netboot_content)."""

from ansible.errors import AnsibleFilterError

KEY_PREFIXES = (
    "ssh-ed25519 ",
    "ssh-rsa ",
    "ecdsa-sha2-",
    "sk-ssh-ed25519@openssh.com ",
    "sk-ecdsa-sha2-",
)
FORBIDDEN = ('"', "\\", "\n")


def ssh_key_lines(sources):
    """Merge public SSH keys from several texts into a unique list.

    Every source is a text with one key per line. Blank lines and lines
    starting with '#' are skipped. Any other line must be a plain public key;
    otherwise an error is raised (for example when a private key file was
    given by mistake). Duplicates (same type and key data, any comment) are
    removed; the order is kept.
    """
    seen = set()
    keys = []
    for text in sources:
        for raw in str(text).splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if not line.startswith(KEY_PREFIXES):
                raise AnsibleFilterError(
                    "Not a public SSH key: '%s...' (did you point to the private key?)" % line[:30])
            if any(c in line for c in FORBIDDEN):
                raise AnsibleFilterError("SSH key contains a quote or backslash: '%s...'" % line[:30])
            fields = line.split()
            ident = (fields[0], fields[1] if len(fields) > 1 else "")
            if ident in seen:
                continue
            seen.add(ident)
            keys.append(line)
    return keys


def plain_value(value):
    """True when a value is safe to put in YAML between double quotes:
    not empty, no quote, no backslash and no whitespace."""
    text = str(value)
    return bool(text) and not any(c in text for c in '"\\') and not any(c.isspace() for c in text)


class FilterModule:
    def filters(self):
        return {"ssh_key_lines": ssh_key_lines, "plain_value": plain_value}
