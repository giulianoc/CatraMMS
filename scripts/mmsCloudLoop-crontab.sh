#!/bin/bash

source ~/mms/mmsCloudLoop/mms-telegram-env.sh

pgrep -f "mmsCloudLoop.sh prod" > /dev/null
if [ $? -ne 0 ]; then
  TELEGRAM_GROUPALARMS_BOT_TOKEN=$MMS_TELEGRAM_GROUPALARMS_BOT_TOKEN_PROD TELEGRAM_GROUPALARMS_ID=$MMS_TELEGRAM_GROUPALARMS_ID_PROD nohup ~/mms/mmsCloudLoop/mmsCloudLoop.sh prod > /dev/null &
fi;

pgrep -f "mmsCloudLoop.sh test" > /dev/null
if [ $? -ne 0 ]; then
  TELEGRAM_GROUPALARMS_BOT_TOKEN=$MMS_TELEGRAM_GROUPALARMS_BOT_TOKEN_TEST TELEGRAM_GROUPALARMS_ID=$MMS_TELEGRAM_GROUPALARMS_ID_TEST nohup ~/mms/mmsCloudLoop/mmsCloudLoop.sh test > /dev/null &
fi;

