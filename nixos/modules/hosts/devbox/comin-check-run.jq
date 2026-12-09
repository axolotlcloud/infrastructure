# Maps comin's state to check runs, one {sha, run} line for the last
# deployment's commit and, if different, the commit being built.
# Check runs are public, so they hold no comin error messages.

def time: if . then sub("\\.[0-9]+Z$"; "Z") else null end;

# comin's step states, in GitHub's terms.
def result:
  if . == "evaluated" or . == "built" or . == "done" then "`success`"
  elif . == "failed" then "`failure`"
  elif . == "evaluating" or . == "building" or . == "running" then "`in progress`"
  else "`waiting`"
  end;

def took($from; $to):
  if $from and $to then "\(($to | time | fromdateiso8601) - ($from | time | fromdateiso8601))s" else "" end;

def summary($generation; $deployment):
  "| Step | Result | Time |\n|---|---|---|\n"
  + "| Evaluate | \($generation.evalStatus | result) | \(took($generation.evalStartedAt; $generation.evalEndedAt)) |\n"
  + if $generation.evalStatus == "failed" then ""
    else "| Build | \($generation.buildStatus | result) | \(took($generation.buildStartedAt; $generation.buildEndedAt)) |\n"
    end
  + if $deployment then "| Deploy | \($deployment.status | result) | \(took($deployment.startedAt; $deployment.endedAt)) |\n" else "" end;

# A run without a conclusion is in progress.
def run($generation; $deployment; $title; $conclusion; $completedAt):
  select(($generation.selectedCommitId // "") != "")
  | {
      sha: $generation.selectedCommitId,
      run: {
        status: (if $conclusion then "completed" else "in_progress" end),
        conclusion: $conclusion,
        started_at: ($generation.evalStartedAt | time),
        completed_at: (if $conclusion then $completedAt | time else null end),
        output: {title: $title, summary: summary($generation; $deployment)}
      } | with_entries(select(.value != null))
    };

.deployer.deployment as $deployment
| .builder.generation as $generation
| (
    $deployment // empty
    | if .status == "done" then run(.generation; .; "Deployed"; "success"; .endedAt)
      elif .status == "failed" then run(.generation; .; "Deployment failed"; "failure"; .endedAt)
      elif .status == "init" or .status == "running" then run(.generation; .; "Deploying"; null; null)
      else empty
      end
  ),
  (
    $generation // empty
    | select(.selectedCommitId != $deployment.generation.selectedCommitId)
    | if .evalStatus == "initialized" or .evalStatus == "evaluating" then run(.; null; "Evaluating"; null; null)
      elif .evalStatus == "failed" then run(.; null; "Evaluation failed"; "failure"; .evalEndedAt)
      elif .buildStatus == "initialized" or .buildStatus == "building" then run(.; null; "Building"; null; null)
      elif .buildStatus == "failed" then run(.; null; "Build failed"; "failure"; .buildEndedAt)
      # comin doesn't redeploy a build that's already running.
      elif .outPath == $deployment.generation.outPath and $deployment.status == "done" then
        run(.; null; "Deployed (unchanged)"; "success"; .buildEndedAt)
      else run(.; null; "Waiting to deploy"; null; null)
      end
  )
