"""What the shed knows. The rules are in the other files."""
from shed.people import Member


class Shed:
    def __init__(self):
        self.members = {}  # number: Member
        self.tools = {}  # code: name
        self.loans = []  # every loan ever made, the oldest first
        self.line = {}  # tool code: numbers of the members who wait, the first in line at the front
        self.outbox = []  # (mail, text); the page sends and empties it each minute
        self.diary = []  # a line per evening round

    def join(self, name, mail, until):
        number = max(self.members, default=100) + 1
        self.members[number] = Member(number, name, mail, until)
        return number

    def own(self, code, name):
        self.tools[code] = name

    def loan_of(self, tool):
        """The open loan of a tool, or None when it hangs on the wall."""
        for loan in self.loans:
            if loan.tool == tool and not loan.back:
                return loan
        return None
