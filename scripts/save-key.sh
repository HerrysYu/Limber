#!/bin/zsh
# 把 OpenAI 的 API key 存进钥匙串。
#
# key 只经过管道：不出现在命令历史、进程参数和日志里。
# 不用 `security … -w` 自带的提示：它可能只收前 128 个字，而现在的 key 更长，会被悄悄截断。
set -eu
service="${LIMBER_KEY_SERVICE:-limber.openai}"

printf '粘贴 API key，然后按回车（不会显示出来）：'
read -rs key
printf '\n'
key="${key//[[:space:]]/}"

if [[ ! "$key" =~ '^sk-[A-Za-z0-9_-]{20,}$' ]]; then
  print '这不像 OpenAI 的 key，没有存。'
  exit 1
fi

# printf 是 shell 自带的，key 不会出现在进程列表里。
printf 'add-generic-password -U -s %s -a openai -w %s\n' "$service" "$key" | security -i >/dev/null

saved="$(security find-generic-password -s "$service" -a openai -w)"
if [[ "$saved" == "$key" ]]; then
  print "存好了，一共 ${#key} 个字。"
else
  print '存进去的和粘贴的对不上，请再跑一次。'
  exit 1
fi
