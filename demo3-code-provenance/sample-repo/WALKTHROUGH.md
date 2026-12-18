# Sample repo walkthrough: contoso-support-tools

```bash
# 0. once: create the repo (optionally with a GitHub remote that has the 4 repo variables set)
demo3-code-provenance/sample-repo/setup-sample-repo.sh ~/demo/contoso-support-tools git@github.com:<org>/contoso-support-tools.git --key copilot-dev-a
cd ~/demo/contoso-support-tools
python -m pytest -q                              # 3 passed: the weekend bug isn't covered yet
code .                                           # VS Code with GitHub Copilot

# 1. optional marker: start of the AI-assisted work (the hook otherwise uses the previous commit's time)
<kit>/demo3-code-provenance/bin/ai-session start

# 2. VS Code: Chat > model picker > "gpt-6.1-sol (Contoso AI Gateway)" > Agent mode, and ask:
#    "A P2 ticket opened on Friday shows as breached on Saturday. Fix the bug in src/ticket_sla.py
#     and add a pytest test for a ticket opened on Friday."
#    Copilot reads the file, edits add_business_days (weekday() < 5), adds a test and offers to run pytest.
#    Every model call goes to https://<gw>/default/models/openai/v1/responses with the copilot-dev-a key.

# 3. commit (VS Code Source Control or the terminal): the hook adds the trailers
git add -A && git commit -m "fix(sla): skip weekends when adding business days"
git log -1        # AI-Session-Id / AI-Client / AI-Gateway / AI-Gateway-Key / AI-Window-Start / AI-Window-End
                  # + Co-authored-by: Copilot <copilot@github.com> if VS Code added it (git.addAICoAuthor)

# 4. local report (2-5 minutes after the calls, while logs are ingested)
python tools/ai-provenance/provenance_report.py --commit HEAD --developers-csv <kit>/infra/developers.csv

# 5. the other way: from the gateway's activity for the key back to the commit
python tools/ai-provenance/provenance_report.py --reverse --key copilot-dev-a --lookback 4h

# 6. push: GitHub Actions posts the same report as job summary + commit status (+ PR comment on a PR)
git switch -c fix/sla-weekends && git push -u origin fix/sla-weekends && gh pr create --fill
```

Fallback without VS Code (custom-models policy not enabled yet, or no network for VS Code):

```bash
python <kit>/demo3-code-provenance/copilot_traffic_simulator.py      # 4 Responses API calls with the copilot-dev-a key
git add -A && git commit -F .git/ai-suggested-commit-msg.txt && git log -1
```

Reset between rehearsals: `git reset --hard <initial-commit> && git clean -fd && rm -f .git/ai-session.json`.
