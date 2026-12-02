"""Filters for the Raspberry Pi bootloader (EEPROM) configuration."""


def _expected_lines(expected):
    return ["%s=%s" % (key, value) for key, value in expected.items()]


def eeprom_merge(current, expected):
    """Return a new EEPROM configuration with the expected settings.

    The expected KEY=VALUE lines go before the first [section], so they apply
    to every boot mode. Existing lines for these keys are removed; all other
    settings are kept unchanged.
    """
    ours = _expected_lines(expected)
    out = []
    done = False
    for line in str(current).splitlines():
        key = line.split("=", 1)[0]
        if "=" in line and key in expected:
            continue
        if line.startswith("[") and not done:
            out.extend(ours)
            done = True
        out.append(line)
    if not done:
        out.extend(ours)
    return "\n".join(out) + "\n"


def eeprom_missing(current, expected):
    """List the expected keys whose value differs in the configuration.

    The last occurrence of a key wins; values are compared case-insensitively
    and without whitespace (0xF241 equals 0xf241).
    """
    values = {}
    for line in str(current).splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = "".join(value.split()).lower()
    return [key for key, value in expected.items()
            if values.get(key) != "".join(str(value).split()).lower()]


class FilterModule:
    def filters(self):
        return {"eeprom_merge": eeprom_merge, "eeprom_missing": eeprom_missing}
