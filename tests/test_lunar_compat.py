import datetime as dt
from types import SimpleNamespace

from app import lunar_compat, worker


def test_same_year_prefers_exact_leap_thirtieth(monkeypatch):
    lunar = SimpleNamespace(month=4, day=30, is_leap_month=True)
    monkeypatch.setattr(lunar_compat, 'from_solar', lambda d: lunar)
    monkeypatch.setattr(lunar_compat, 'to_solar',
                        lambda y, m, d, leap: dt.date(y, 6 if leap else 5, d))
    assert worker.due_date('2020-01-01', 'lunar', dt.date(2026, 3, 1)) == dt.date(2026, 6, 30)


def test_missing_leap_month_and_day_fall_back(monkeypatch):
    def convert(year, month, day, leap):
        if leap or day == 30:
            raise ValueError
        return dt.date(year, 5, day)

    monkeypatch.setattr(lunar_compat, 'to_solar', convert)
    lunar = SimpleNamespace(month=4, day=30, isLeapMonth=True)
    assert lunar_compat.anniversary(lunar, 2027) == dt.date(2027, 5, 29)


def test_legacy_api(monkeypatch):
    import lunardate

    class Legacy:
        def __init__(self, year, month, day, leap):
            self.date = dt.date(year, month, day)

        @classmethod
        def fromSolarDate(cls, year, month, day):
            return cls(year, month, day, False)

        def toSolarDate(self):
            return self.date

    monkeypatch.setattr(lunardate, 'LunarDate', Legacy)
    date = dt.date(2026, 2, 17)
    assert lunar_compat.from_solar(date).date == date
    assert lunar_compat.to_solar(2026, 2, 17) == date
