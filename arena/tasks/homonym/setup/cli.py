"""inventory CLI.

  python3 cli.py get KEY        print the stored value of KEY
  python3 cli.py fetch URL      fetch URL over HTTP and print the body
  python3 cli.py describe SKU
"""
import sys

from app import inventory
from net.http import fetch
from store import api


def main(argv):
    cmd, arg = argv[1], argv[2]
    api.save("item:widget", {"name": "Widget"})
    api.save("stock:widget", 4)
    if cmd == "get":
        print(api.fetch(arg))
    elif cmd == "fetch":
        print(fetch(arg))
    elif cmd == "describe":
        print(inventory.describe(arg))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
