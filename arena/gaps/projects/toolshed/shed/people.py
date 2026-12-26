from dataclasses import dataclass


@dataclass
class Member:
    number: int
    name: str
    mail: str
    until: str  # the last day of the membership


@dataclass
class Loan:
    tool: str
    number: int  # the member's
    out: str
    due: str
    back: str = ""  # empty while the tool is out
