"""
Refuses a courses scrape that lost a department, before it replaces the catalog.

On 2026-12-09 Testudo sent back no courses for CMSC and COMM. The run filed
both departments as having no courses, and replace_catalog() deleted all 162
of their courses. ci.py let it through: it checks only the total, and 4,425
courses is far over its 2,000-row floor. Sections stayed empty as well, since
the 30-minute sections runs take their course list from the database. A
department dropping out of an otherwise healthy scrape barely moves the total,
so the check has to be per department. It also has to run before the write,
because after it the database no longer remembers what the department had.

The database's current catalog is the baseline. Between runs of one term a
department's course count changes by a course or two, so a department that
drops to zero (or to less than half) has almost certainly been misread. At a
term bump the counts are compared with the outgoing term, and a real change
can trip the check. Pass --allow-department-drop to main.py to write the
catalog anyway.
"""

from __future__ import annotations

from collections import Counter

# Departments smaller than this are left out of the check. Small departments
# can fall to zero or halve with a single course, so a real change looks the
# same as a misread one.
MIN_PREVIOUS_COURSES = 10

# The smallest share of its current course count a department may keep.
MIN_KEPT_RATIO = 0.5


def dept_of(course_code: str) -> str:
    return course_code[:4]


def count_by_dept(course_codes) -> Counter:
    return Counter(dept_of(code) for code in course_codes)


def find_department_drops(previous: Counter, scraped: Counter) -> list[str]:
    """
    One line per department whose scraped course count fell too far.

    Only departments with at least MIN_PREVIOUS_COURSES courses in the
    database are checked.
    """
    drops = []
    for dept, before in sorted(previous.items()):
        if before < MIN_PREVIOUS_COURSES:
            continue
        after = scraped.get(dept, 0)
        if after < before * MIN_KEPT_RATIO:
            drops.append(f"{dept}: {before} -> {after} courses")
    return drops


def check_department_counts(scraped_courses: list[dict], previous_codes: list[str]):
    """
    Raises SystemExit naming each department that lost too many courses.

    `previous_codes` are the course codes in the database now, and
    `scraped_courses` are the rows about to replace them.
    """
    drops = find_department_drops(
        count_by_dept(previous_codes),
        count_by_dept(c["course_code"] for c in scraped_courses),
    )
    if not drops:
        return
    detail = (
        "Refusing to replace the catalog: these departments lost most or all "
        "of their courses compared with the database, which usually means "
        "Testudo answered with a page that held no courses:\n"
        + "\n".join(f"  - {d}" for d in drops)
        + "\n\nThe database was not changed. Re-run the scrape. If the drop is "
        "real (e.g. right after a --term bump), re-run main.py with "
        "--allow-department-drop."
    )
    raise DepartmentDropError(detail)


class DepartmentDropError(SystemExit):
    def __init__(self, detail: str):
        super().__init__(detail)
        self.detail = detail
