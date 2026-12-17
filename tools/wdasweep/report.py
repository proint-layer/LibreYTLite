"""Reading a sweep back out of the logs."""
import re

def flags_in_log(text):
    return set(re.findall(r"FLAGREAD ([A-Za-z0-9_]+)", text))
