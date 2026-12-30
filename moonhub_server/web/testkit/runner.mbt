///|
pub let report_test_workflow : String =
  #|name: Reports
  #|on: workflow_dispatch
  #|jobs:
  #|  report:
  #|    runs-on: [self-hosted, linux]
  #|    steps:
  #|      - id: first
  #|        run: |
  #|          printf '::add-mask::report-secret\n'
  #|          printf '## First summary\nreport-secret\n<script>alert(1)</script>\n[bad](javascript:alert)\n' >> "$GITHUB_STEP_SUMMARY"
  #|          printf '::error file=src/main.mbt,line=12,endLine=14,col=8,endColumn=5,title=Problem::report-secret <script>alert(2)</script>\n'
  #|      - id: second
  #|        run: |
  #|          printf '## Second summary\nAll done\n' >> "$GITHUB_STEP_SUMMARY"
  #|          printf '::notice::completed successfully\n'
