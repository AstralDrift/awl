"""The letters of an evening."""
from shed import loans
from shed.days import between


def daily(shed, day):
    """[(mail, text)] for the late tools: on the first day, then once a week, so that nobody gets one every evening."""
    letters = []
    for loan in loans.late(shed, day):
        days = between(loan.due, day)
        if days % 7 == 1:
            who = shed.members[loan.number]
            letters.append((who.mail, f"{shed.tools[loan.tool]} was due on {loan.due}. Please bring it back."))
    return letters
