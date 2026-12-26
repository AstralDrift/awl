"""Who waits for a tool."""


def wait(shed, tool, number):
    """Puts a member at the end of the line, once. Returns the place in line, from 1."""
    line = shed.line.setdefault(tool, [])
    if number not in line:
        line.append(number)
    return line.index(number) + 1


def first(shed, tool):
    line = shed.line.get(tool)
    return line[0] if line else None


def leave(shed, tool, number):
    if number in shed.line.get(tool, []):
        shed.line[tool].remove(number)
