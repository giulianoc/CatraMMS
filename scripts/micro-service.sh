#!/bin/bash

if [ $# -ne 2 ]
then
	echo "Usage $0 command (start | stop | status) service-name (i.e.: cibortv, catrammswebservices)"

	exit
fi


command=$1
serviceName=$2

if [ "$command" != "start" -a "$command" != "stop" -a "$command" != "status" ]
then
	echo "Usage $0 start | stop  | status"

	exit
fi

PIDFILE=/var/mms/pids/$serviceName.pid

if [ "$command" == "start" ]
then
	if [ -f /etc/$serviceName.env ]; then
		source /etc/$serviceName.env
	fi
	# nohup e redirect di stdin/stdout/stderr: il servizio si stacca dal terminale,
	# così una sessione ssh che lancia lo start può terminare (altrimenti resta appesa)
	nohup /opt/mms/$serviceName-0.1/bin/$serviceName \
		> /var/mms/logs/$serviceName.stdout.log 2>&1 < /dev/null &
	pid=$!
	echo "$pid" > $PIDFILE
elif [ "$command" == "status" ]
then
	ps -ef | grep $serviceName | grep -v grep | grep -v status
elif [ "$command" == "stop" ]
then
	kill -9 $( cat $PIDFILE )
fi

