#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

ENVIRONMENT="$(python3 -c "import json,os; print(json.loads(os.environ.get('JOB_INPUTS_JSON','{}')).get('environment','prod'))")"
AWS_REGION="${AWS_REGION:-us-east-1}"
ECR_REPOSITORY="${ECR_REPOSITORY:-skipset-data}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

"$PY" -m pip install -q --upgrade pip
"$PY" -m pip install -q ruff==0.16.* boto3
ruff check .
"$PY" -m py_compile $(git ls-files '*.py')
# The detect-schedule templates are shared and mirror prod: a schedule ENABLED there
# for a covered prod county does not exist on dev, which the guard reads as "would
# start scraping on create" and fails. This deploy never applies those templates, so
# the guard only keeps them honest against prod.
if [ "$ENVIRONMENT" = "prod" ]; then
  "$PY" scripts/check_schedule_states.py --environment "$ENVIRONMENT" --region "$AWS_REGION"
fi

SHA="$(git rev-parse HEAD)"
IMAGE_TAG="$SHA"
CLUSTER="skipset-$ENVIRONMENT"

RUNNING=""
for service in api process outreach detect; do
  TD="$(aws ecs describe-services --cluster "$CLUSTER" --services "skipset-$service-$ENVIRONMENT" \
    --query 'services[0].taskDefinition' --output text 2>/dev/null || true)"
  [ -n "$TD" ] && [ "$TD" != "None" ] || continue
  RUNNING="$(aws ecs describe-task-definition --task-definition "$TD" \
    --query "taskDefinition.containerDefinitions[?contains(image, '$ECR_REPOSITORY')]|[0].image" \
    --output text 2>/dev/null | awk -F: '{print $NF}')"
  [ -n "$RUNNING" ] && break
done
# curl, not gh: the CI host has no gh, so this compare failed silently on every
# deploy, read "unknown" and let stale commits through.
GH_TOK="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
if [[ "$RUNNING" =~ ^[0-9a-f]{40}$ ]] && [ "$RUNNING" != "$SHA" ] && [ -n "$GH_TOK" ]; then
  STATUS="$(curl -fsS -m 20 -H "Authorization: Bearer $GH_TOK" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${JOB_REPO}/compare/${RUNNING}...${SHA}?per_page=1" | jq -r '.status // "unknown"')" \
    || STATUS=unknown
  echo "$CLUSTER runs ${RUNNING:0:12}; deploy ${SHA:0:12} ($STATUS)"
  if [ "$STATUS" = "behind" ]; then
    echo "Refusing stale deploy: commit is older than what $CLUSTER runs" >&2
    exit 0
  fi
fi

if [ -n "${CODEBUILD_PROJECT:-}" ]; then
  BUILD_ID="$(aws codebuild start-build \
    --project-name "$CODEBUILD_PROJECT" \
    --environment-variables-override name=IMAGE_TAG,value="$IMAGE_TAG",type=PLAINTEXT \
    --source-version "$SHA" \
    --query 'build.id' --output text)"
  echo "CodeBuild $BUILD_ID"
  while true; do
    STATUS="$(aws codebuild batch-get-builds --ids "$BUILD_ID" --query 'builds[0].buildStatus' --output text)"
    case "$STATUS" in
      SUCCEEDED) break ;;
      FAILED|FAULT|STOPPED) echo "CodeBuild failed: $STATUS" >&2; exit 1 ;;
      *) sleep 15 ;;
    esac
  done
else
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
  IMG="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPOSITORY"
  docker build -t "$IMG:$IMAGE_TAG" -t "$IMG:latest" .
  docker push "$IMG:$IMAGE_TAG"
  docker push "$IMG:latest"
fi
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
IMAGE="$REGISTRY/$ECR_REPOSITORY:$IMAGE_TAG"

# skipset.data owns the list (infra/ecs-services.txt, checked against its ECS stack
# by tests/test_outreach_send_role.py). The fallback is the list from before it did.
SERVICES="api detect process outreach outreach-send"
if [ -f infra/ecs-services.txt ]; then
  SERVICES="$(grep -v '^[[:space:]]*#' infra/ecs-services.txt | xargs)"
fi
[ -n "$SERVICES" ] || { echo "infra/ecs-services.txt lists no services" >&2; exit 1; }

# Each refreshed service as name|new-task-definition|desiredCount, for the checks below.
REFRESHED=""
for service in $SERVICES; do
  NAME="skipset-$service-$ENVIRONMENT"
  read -r STATUS CURRENT DESIRED < <(aws ecs describe-services --cluster "$CLUSTER" --services "$NAME" \
    --query 'services[0].[status,taskDefinition,desiredCount]' --output text 2>/dev/null || echo "MISSING - 0")
  [ "$STATUS" = "ACTIVE" ] || continue
  aws ecs describe-task-definition --task-definition "$CURRENT" --query 'taskDefinition' --output json \
    | jq --arg img "$IMAGE" --arg repo "$ECR_REPOSITORY" '
        .containerDefinitions |= map(if (.image | contains($repo)) then .image = $img else . end)
        | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)
      ' > /tmp/td-"$service".json
  NEW="$(aws ecs register-task-definition --cli-input-json file:///tmp/td-"$service".json --query 'taskDefinition.taskDefinitionArn' --output text)"
  aws ecs update-service --cluster "$CLUSTER" --service "$NAME" --task-definition "$NEW" >/dev/null
  REFRESHED="$REFRESHED $NAME|$NEW|$DESIRED"
done
[ -n "$REFRESHED" ] || { echo "no services refreshed" >&2; exit 1; }

# A refreshed service is not a shipped one. Until these checks were lost in the move
# off GitHub Actions, the deploy waited for each rollout and compared the image ECS
# runs with the one this job pushed. Without them a crash-looping build reads green:
# the circuit breaker rolls the service back to the old image and nothing says so.
PROBLEMS=""
STARVED=""
problem() { echo "ERROR: $*" >&2; PROBLEMS="$PROBLEMS"$'\n'"- $*"; }
capacity_short() {
  aws ecs describe-services --cluster "$CLUSTER" --services "$1" \
    --query 'services[0].events[:10].message' --output text 2>/dev/null | grep -qi 'Capacity is unavailable'
}

# 1. Wait for every rollout. A service at desiredCount 0 (detect off-hours, dev
#    scaled down to save cost) has nothing to roll out and is skipped.
BUDGET="${STABILIZE_BUDGET_SECONDS:-900}"
WAIT_ON=""
for entry in $REFRESHED; do
  IFS='|' read -r NAME NEW DESIRED <<<"$entry"
  if [ "$DESIRED" = "0" ]; then echo "$NAME wants no tasks; not waiting on it"; else WAIT_ON="$WAIT_ON $entry"; fi
done
DEADLINE=$(( $(date +%s) + BUDGET ))
while [ -n "$WAIT_ON" ]; do
  PENDING=""
  for entry in $WAIT_ON; do
    IFS='|' read -r NAME NEW DESIRED <<<"$entry"
    read -r TD STATE < <(aws ecs describe-services --cluster "$CLUSTER" --services "$NAME" \
      --query 'services[0].deployments[?status==`PRIMARY`]|[0].[taskDefinition,rolloutState]' \
      --output text 2>/dev/null || echo "UNKNOWN UNKNOWN")
    if [ "$TD" = "UNKNOWN" ] || [ "$TD" = "None" ]; then
      PENDING="$PENDING $entry"
    elif [ "$TD" != "$NEW" ]; then
      problem "$NAME moved off this build to ${TD##*/}: rolled back because its new tasks would not start (see the service's events), or a newer deploy took over"
    elif [ "$STATE" = "FAILED" ]; then
      problem "$NAME rollout failed"
    elif [ "$STATE" = "COMPLETED" ]; then
      echo "$NAME stable on ${NEW##*/}"
    else
      PENDING="$PENDING $entry"
    fi
  done
  WAIT_ON="$PENDING"
  [ -n "$WAIT_ON" ] || break
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    for entry in $WAIT_ON; do
      NAME="${entry%%|*}"
      if capacity_short "$NAME"; then
        # Fargate Spot running out is AWS's, not the build's: ECS keeps placing the
        # new task definition. The image check below says what is serving meanwhile.
        echo "WARNING: $NAME not stable after ${BUDGET}s: Fargate capacity unavailable" >&2
      else
        problem "$NAME did not stabilise within ${BUDGET}s"
      fi
    done
    break
  fi
  sleep 15
done

# 2. Every task of every service that wants tasks runs the image this job pushed.
#    Compare digests, not tags: the tag on a stale task definition can look right.
WANT="$(aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids imageTag="$IMAGE_TAG" \
  --query 'imageDetails[0].imageDigest' --output text)"
echo "expected digest $WANT (tag ${IMAGE_TAG:0:12})"
for entry in $REFRESHED; do
  IFS='|' read -r NAME NEW DESIRED <<<"$entry"
  [ "$DESIRED" != "0" ] || continue
  TASKS="$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$NAME" --desired-status RUNNING \
    --query 'taskArns' --output text 2>/dev/null || true)"
  if [ -z "$TASKS" ] || [ "$TASKS" = "None" ]; then
    if capacity_short "$NAME"; then
      STARVED="$STARVED $NAME"
      problem "$NAME wants $DESIRED task(s) and runs none: Fargate capacity unavailable (ECS keeps retrying; re-running the deploy won't help)"
    else
      problem "$NAME wants $DESIRED task(s) and runs none"
    fi
    continue
  fi
  # shellcheck disable=SC2086
  GOT="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks $TASKS \
    --query "tasks[].containers[?contains(image, '$ECR_REPOSITORY')].imageDigest[]" --output text | tr '\t' '\n' | sort -u | xargs)"
  [ "$GOT" != "$WANT" ] || { echo "$NAME runs this build"; continue; }
  GOT="$(for d in $GOT; do printf '%s ' "${d:0:19}"; done | xargs)"
  problem "$NAME runs ${GOT:-no image} instead of this build (${WANT:0:19})"
done

# 3. Prod serves its API.
if [ "$ENVIRONMENT" = "prod" ]; then
  HEALTHY=0
  for _ in {1..12}; do
    if curl -fsS "https://api.skipset.co/healthz"; then HEALTHY=1; break; fi
    sleep 10
  done
  [ "$HEALTHY" = 1 ] || problem "https://api.skipset.co/healthz failing"
fi

[ -n "$PROBLEMS" ] || { echo "deploy landed: ${SHA:0:12} on$(for e in $REFRESHED; do printf ' %s' "${e%%|*}"; done)"; exit 0; }

# Tell ops. A red job on the CI page alone is easy to miss. Never masks the failure.
TOKEN="$(aws secretsmanager get-secret-value --secret-id skipset/telegram --query SecretString --output text 2>/dev/null || true)"
CHAT="$(aws secretsmanager get-secret-value --secret-id skipset/telegram-ops-chat --query SecretString --output text 2>/dev/null || true)"
if [ -n "$TOKEN" ] && [ -n "$CHAT" ]; then
  HEAD="🟥 $ENVIRONMENT deploy of ${SHA:0:12} did not land"
  [ -z "$STARVED" ] || HEAD="🟧 $ENVIRONMENT deploy of ${SHA:0:12}: services waiting on Fargate capacity"
  TEXT="$HEAD$PROBLEMS"
  [ -z "${JOB_ID:-}" ] || TEXT="$TEXT"$'\n'"${SKIPSET_CI_PUBLIC_URL:-https://ci.skipset.co}/v1/jobs/$JOB_ID"
  curl -fsS -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" \
    --data-urlencode "chat_id=$CHAT" --data-urlencode "text=$TEXT" >/dev/null && echo "ops alerted" || true
fi
exit 1
