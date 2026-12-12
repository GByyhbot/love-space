"""Calendar conversion for the pinned lunardate 0.2 and newer 0.3 API."""


def from_solar(day):
    from lunardate import LunarDate
    convert = getattr(LunarDate, 'from_solar_date', None) or LunarDate.fromSolarDate
    return convert(day.year, day.month, day.day)


def to_solar(year, month, day, leap=False):
    from lunardate import LunarDate
    lunar = LunarDate(year, month, day, leap)
    convert = getattr(lunar, 'to_solar_date', None) or lunar.toSolarDate
    return convert()


def is_leap(lunar):
    return lunar.is_leap_month if hasattr(lunar, 'is_leap_month') else lunar.isLeapMonth


def anniversary(lunar, year):
    # Prefer the exact anniversary. Only fall back if that month/day does not exist.
    for leap in ((True, False) if is_leap(lunar) else (False,)):
        for day in ((30, 29) if lunar.day == 30 else (lunar.day,)):
            try:
                return to_solar(year, lunar.month, day, leap)
            except ValueError:
                continue
    return None
