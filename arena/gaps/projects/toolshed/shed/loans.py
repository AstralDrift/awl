"""Lending and bringing back."""
from shed import line
from shed.days import plus
from shed.people import Loan

DAYS = 14


class Refused(Exception):
    pass


def check(shed, tool, number, day):
    """Raises Refused when this member cannot have this tool today."""
    if shed.members[number].until < day:
        raise Refused("the membership has ended")
    if shed.loan_of(tool):
        raise Refused("the tool is out")
    if line.first(shed, tool) not in (None, number):
        raise Refused("somebody else is first in line")


def lend(shed, tool, number, day):
    check(shed, tool, number, day)
    line.leave(shed, tool, number)
    loan = Loan(tool, number, day, plus(day, DAYS))
    shed.loans.append(loan)
    return loan


def bring_back(shed, tool, day):
    loan = shed.loan_of(tool)
    if not loan:
        raise Refused("the tool is not out")
    loan.back = day
    return loan


def swap(shed, old, new, day):
    """The member at the counter has the wrong tool: the new one goes out for the days the old one had left."""
    was = shed.loan_of(old)
    if not was:
        raise Refused("the tool is not out")
    check(shed, new, was.number, day)
    line.leave(shed, new, was.number)
    was.back = day
    loan = Loan(new, was.number, day, was.due)
    shed.loans.append(loan)
    return loan


def late(shed, day):
    """Open loans past their due day. On the due day itself a tool is not late: the shed is open until eight."""
    return [loan for loan in shed.loans if not loan.back and loan.due < day]
