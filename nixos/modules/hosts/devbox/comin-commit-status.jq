# Maps comin's state to "sha state description" lines (tab-separated) for the
# last deployment's commit and, if different, the commit being built.
# Statuses are public, so descriptions are fixed text.

def status($sha; $state; $description):
  select($sha != null and $sha != "") | [$sha, $state, $description] | @tsv;

.deployer.deployment as $deployment
| .builder.generation as $generation
| (
    $deployment // empty
    | .generation.selectedCommitId as $sha
    | if .status == "done" then status($sha; "success"; "Deployed")
      elif .status == "failed" then status($sha; "failure"; "Deployment failed")
      elif .status == "init" or .status == "running" then status($sha; "pending"; "Deploying")
      else empty
      end
  ),
  (
    $generation // empty
    | select(.selectedCommitId != $deployment.generation.selectedCommitId)
    | .selectedCommitId as $sha
    | if .evalStatus == "initialized" or .evalStatus == "evaluating" then status($sha; "pending"; "Evaluating")
      elif .evalStatus == "failed" then status($sha; "failure"; "Evaluation failed")
      elif .buildStatus == "initialized" or .buildStatus == "building" then status($sha; "pending"; "Building")
      elif .buildStatus == "failed" then status($sha; "failure"; "Build failed")
      # comin doesn't redeploy a build that's already running.
      elif .outPath == $deployment.generation.outPath and $deployment.status == "done" then
        status($sha; "success"; "Deployed (unchanged)")
      else status($sha; "pending"; "Waiting to deploy")
      end
  )
