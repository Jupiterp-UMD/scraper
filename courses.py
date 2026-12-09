from bs4 import BeautifulSoup
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from progress import CourseScrapingProgress
import requests
import time

# Logging progress
course_progress = CourseScrapingProgress(interval=5)

# Attempts to send the request a total of 3 times by default.
# Testudo can be flaky sometimes.
def send_request(uri: str, attempts_remaining=2) -> BeautifulSoup:
    headers = {
        "User-Agent": "Mozilla/5.0",
        "Content-Type": "application/x-www-form-urlencoded"
    }

    response = requests.post(uri, headers=headers)
    if response.status_code != 200:
        if attempts_remaining > 0:
            return send_request(uri, attempts_remaining - 1)
        else:
            raise Exception(f"Failed to fetch data: {response.status_code}")
    
    return BeautifulSoup(response.text, features='html.parser')

def get_depts(term: str):
    soup = send_request(f"https://app.testudo.umd.edu/soc/{term}")
    dept_containers = soup.select("a.clearfix")
    depts = []
    for container in dept_containers:
        abbrev = container.select_one(".prefix-abbrev")
        name = container.select_one(".prefix-name")
        if not abbrev or not name:
            continue
        depts.append((abbrev.get_text(strip=True), name.get_text(strip=True)))
    return depts

def course_info(course: str, course_doc: BeautifulSoup):
    # Title of course
    title = course_doc.select_one(f"#{course} .course-title").get_text()
    
    # Min credits; also used as default for set number of credits
    min_credits = int(course_doc.select_one(f"#{course} .course-min-credits").get_text())
    
    # Max credits; if not a range, there is no max
    max_credits_raw = course_doc.select_one(f"#{course} .course-max-credits")
    if max_credits_raw is None:
        max_credits = None
    else:
        max_credits = int(max_credits_raw.get_text())
    
    # GenEds
    gen_eds = list(
        map(lambda x: x.get_text(),
            course_doc.select(f"#{course} .course-subcategory a")))
    if len(gen_eds) == 0:
        gen_eds = None

    # Conditions (e.g. prerequisites)
    conditions = list(
        map(lambda x: x.get_text(),
            course_doc.select(f"#{course} .approved-course-texts-container :nth-child(1) .approved-course-text > div > div > div")))
    if len(conditions) == 0:
        conditions = None
    
    # Course description
    description_raw = course_doc.select_one(f"#{course} .approved-course-texts-container :nth-child(2) .approved-course-text")
    if description_raw is None:
        description_raw = course_doc.select_one(f"#{course} .approved-course-text")
    if description_raw is None:
        description_raw = course_doc.select_one(f"#{course} .course-text")
    description = None if description_raw is None else description_raw.get_text()

    course_progress.increment_courses_parsed()

    return {
        "course_code": course,
        "name": title,
        "min_credits": min_credits,
        "max_credits": max_credits,
        "gen_eds": gen_eds,
        "conditions": conditions,
        "description": description,
    }

def _course_ids(course_doc: BeautifulSoup) -> list[str]:
    return [x.get_text() for x in course_doc.find_all(class_="course-id")]

# Extra fetches of a department page that came back with no courses, and the
# pause before each one.
#
# Testudo sometimes answers 200 with a page that holds no courses. On
# 2026-12-09 at 08:20 UTC the 12-hourly run got that for CMSC and COMM. Each page
# came back in under 5 seconds, where the real ~500 KB page takes over 15 to
# parse. send_request() only retries on the status code, so both departments
# were filed as having no courses, and replace_catalog() deleted all 162 of
# them until a hand-run rescrape 13 hours later. A department really can be
# listed with nothing offered, so an empty page is retried, not refused.
# check_department_counts() in catalog_guard.py stops the write if the page
# stays empty for a department the database has courses for.
EMPTY_PAGE_RETRIES = 2
EMPTY_PAGE_BACKOFF_SECONDS = 3

def get_courses_for_dept(dept: str, term: str):
    course_progress.mark_dept_sending_req(dept)
    uri = f"https://app.testudo.umd.edu/soc/{term}/{dept}"
    course_doc = send_request(uri)
    course_ids = _course_ids(course_doc)
    for attempt in range(EMPTY_PAGE_RETRIES):
        if course_ids:
            break
        time.sleep(EMPTY_PAGE_BACKOFF_SECONDS * (attempt + 1))
        course_doc = send_request(uri)
        course_ids = _course_ids(course_doc)
    course_progress.mark_dept_parsing(dept)
    course_progress.increment_courses_resolved(len(course_ids))

    # Get all course info and return
    course_info_fn_with_docs = partial(course_info, course_doc=course_doc)
    result = list(map(course_info_fn_with_docs, course_ids))

    course_progress.mark_dept_complete(dept)
    return result

def scrape_courses(term: str, depts: list[str]):
    course_progress.total_depts = len(depts)
    get_courses_for_dept_with_term = partial(get_courses_for_dept, term=term)
    workers = 4
    course_progress.start_logging(num_workers=workers)
    with ThreadPoolExecutor(max_workers=workers) as executor:
        courses_lists = list(executor.map(get_courses_for_dept_with_term, depts))
    course_progress.stop_logging()
    courses = [course for sublist in courses_lists for course in sublist]
    return courses
