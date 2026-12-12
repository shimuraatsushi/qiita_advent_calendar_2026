#!/bin/sh
# create-ecs.sh が作成した CloudFormation スタックを削除する。
set -eu

region=us-east-1
stack_name=${STACK_NAME:-ecs-web-demo}
export AWS_PAGER=""

command -v aws >/dev/null || { echo 'AWS CLI が必要です。' >&2; exit 1; }

printf 'スタック %s (%s) を削除します。\n' "$stack_name" "$region"
aws cloudformation delete-stack --region "$region" --stack-name "$stack_name"

printf '削除完了を待っています。\n'
aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$stack_name"
printf '削除完了: %s\n' "$stack_name"
