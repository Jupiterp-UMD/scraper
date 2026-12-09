import argparse
from courses import scrape_courses, get_depts
from sections import scrape_sections
from instructor_registry import reconcile_instructors
from db import replace_catalog, download_course_codes
from catalog_guard import check_department_counts, DepartmentDropError
from dotenv import load_dotenv
import os

def parse_args():
    parser = argparse.ArgumentParser(description="Scrape Testudo Schedule of Classes")
    parser.add_argument("--term", help="Term to scrape (e.g., '202508' for Fall 2025)")
    parser.add_argument("--print-output", action="store_true", help="Output results to stdout instead of uploading to DB")
    parser.add_argument("--department", help="Specific department (e.g., CMSC)")
    parser.add_argument("--courses", action="store_true", help="Scrape, parse, and upload all courses")
    parser.add_argument("--sections", action="store_true", help="Scrape, parse, and upload all sections; if `--courses` is not enabled, uses list of courses already present in courses database")
    parser.add_argument("--allow-department-drop", action="store_true", help="Write the catalog even if a department lost most of its courses compared with the database (e.g. after a --term bump); see catalog_guard.py")
    return parser.parse_args()

def guard_department_counts(course_data):
    previous = [c["course_code"] for c in download_course_codes(None)]
    try:
        check_department_counts(course_data, previous)
    except DepartmentDropError as error:
        print(error.detail)
        # Opens an issue the same way a failed ci.py check does. The workflow
        # failing on its own only notifies whoever last edited the cron
        # schedule.
        if os.environ.get("GITHUB_TOKEN"):
            from ci import send_alert
            send_alert("a department lost its courses", error.detail)
        raise

def main():
    load_dotenv()

    args = parse_args()
    if args.sections and not args.term:
        # The swap records the scraped term on section_instructors and decides
        # from it whether to carry the outgoing term into previous_term_courses.
        # A run without one would leave the live rows termless, and the next
        # term change would carry nothing over.
        raise SystemExit("--sections requires --term")

    # Get depts, unless department is specified.
    if args.department:
        depts = ([args.department], "")
    else:
        depts = get_depts(args.term)
    deptCodes = [d[0] for d in depts]

    # Get courses; if section scraping is enabled but courses isn't, get
    # list of courses from DB.
    if args.courses:
        course_data = scrape_courses(args.term, deptCodes)
        # A whole-catalog scrape replaces every department's courses, so a
        # department misread as empty would be deleted. Compare against what
        # the database has before anything is written.
        if not args.department and not args.print_output and not args.allow_department_drop:
            guard_department_counts(course_data)
    elif args.sections:
        course_data = download_course_codes(args.department)
    else:
        course_data = []
    course_codes = [course["course_code"] for course in course_data]

    # Scrape sections from Testudo
    if args.sections:
        sections_data = scrape_sections(args.term, course_codes)

    # Upload departments, courses and sections to DB in one transaction, so the
    # site never reads a half-written catalog. A single-department run does
    # not replace the department list.
    if args.courses or args.sections:
        replace_catalog(
            depts=depts if args.courses and not args.department else None,
            courses=course_data if args.courses else None,
            sections=sections_data if args.sections else None,
            print_output=args.print_output,
        )
    if args.sections:
        # Testudo is now the source of instructor records. Every name in the
        # scrape is resolved to an instructor id, new professors are created,
        # and anything ambiguous goes to `instructor_match_queue` for a human
        # rather than being guessed at. This replaces the nightly PlanetTerp
        # instructor scrape, which no longer exists.
        term = int(args.term) if args.term else None
        # A --department run is a partial scrape: it must not tell the swap
        # its term, or the department would be filed as the whole term in
        # previous_term_courses.
        report = reconcile_instructors(
            sections_data, term, args.print_output, record_term=not args.department
        )
        print(f"Instructors: {report}")

if __name__ == "__main__":
    main()
