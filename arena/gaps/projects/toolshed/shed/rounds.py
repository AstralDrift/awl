"""The evening round, started by the clock at eight."""
from shed import loans, notices


def evening(shed, day, send):
    """Sends the day's letters with send(mail, text) and writes the diary. Returns how many went out."""
    late = loans.late(shed, day)
    if not late:
        shed.diary.append(f"{day} quiet")
        return 0
    letters = notices.daily(shed, day)
    for mail, text in letters:
        send(mail, text)
    shed.diary.append(f"{day} {len(late)} late, {len(letters)} letters")
    return len(letters)
