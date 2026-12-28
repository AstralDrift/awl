- `arena/tb_report.py` and `arena/report.py` say that GitHub and Hugging Face were mapped to `127.0.0.1` only for runs with
  a record of it. They printed it for every result, imported ones too. Each run now records what `/etc/hosts` held as the
  agent started; the reports count verified, failed and unknown runs apart ([docs/benchmarks.md](docs/benchmarks.md)).
