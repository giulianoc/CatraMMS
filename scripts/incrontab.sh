#!/bin/bash

#Comando da eseguire sull'encoder per sapere le tempistiche dei trasferimenti dei chunks verso i delivery servers.
#Controlla i trasferimenti sopra i 10 secs che sono quelli che creano problemi.
#channelDir=5142
#grep INFO incrontab.log | grep "/$channelDir@" | cut -d'@' -f2,14 | awk 'BEGIN { FS="@" } { if ($2 > 10000) printf("%s - %s\n", $1, $2); }'
#Per tutti i channels
#grep INFO incrontab.log | awk 'BEGIN { FS="@" } { if ($14 > 10000) printf("%s\n", $0); }'

debug=1
debug_rsync=0
debug_event=0
#2021-01-08: it has to be a path in home user otherwise incron does not run the script
debugFileName=/home/mms/incrontab.log

source ~/mms/conf/mms-env.sh

start=$(date +%s%3N)
pid=$$

if [ ! -f "$debugFileName" ]; then
	echo "" > $debugFileName
else
	filesize=$(stat -c %s $debugFileName)
	# 1 GB = 1 * 1024 * 1024 * 1024 = 1073741824 bytes
	# 0.5 GB =    512 * 1024 * 1024 =  536870915 bytes
	# 300MB =     300 * 1024 * 1024 =  314572800 bytes
	if (( filesize > 314572800 ))
	then
		cp -f $debugFileName $debugFileName.previous
		echo "" > $debugFileName
	fi              
fi

#if [[ $# -ne 3 && $# -ne 4 ]]
if [[ $# -ne 3 && $# -ne 4 ]]
then
	if [ $debug -eq 1 ]
	then
		echo "$(date +'%Y-%m-%d %H:%M:%S')-$pid: usage $0 <eventName> <channelDirectory> <fileName> [<servers to be synched by rsync on ssh>]" >> $debugFileName
	fi

	exit
fi

eventName=$1 #i.e.: IN_MOVED_TO
channelDirectory=$2 #i.e.: /var/mms/storage/MMSRepository/MMSLive/6/5288
fileName=$3 #i.e.: 5288.m3u8
if [[ $# -eq 4 ]]
then
	serversToBeSynchedByRsyncOnSsh=$4
fi

#Verifica del monitoring (FFMpegWrapper::addToIncrontab, vedi Incrontab.cpp):
#dopo 'incrontab incrontab.txt' l'encoder crea .incrontab_tmp_<encodingJobKey> e lo rinomina in .incrontab_probe_<encodingJobKey>
#(evento IN_MOVED_TO). Se lo script viene chiamato per il probe vuol dire che incrond sta monitorando la directory:
#cancelliamo il file (è la conferma che l'encoder attende) e terminiamo senza rsync.
#Il file temporaneo viene ignorato (può arrivare qui con IN_CLOSE_WRITE se le regole sono generate da genIncrontabForMMSLive.sh).
if [[ "$fileName" == .incrontab_probe_* ]]
then
	rm -f "$channelDirectory/$fileName"
	if [ $debug -eq 1 ]
	then
		echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @INFO@ @$eventName@ @$channelDirectory@ @$fileName@ incrontab probe received" >> $debugFileName
	fi
	exit 0
elif [[ "$fileName" == .incrontab_tmp_* ]]
then
	exit 0
fi

elapsedCopyInMilliSecs=0

#aggiungo il controllo che parallel sia istallato perchè altrimenti rsync non funziona e non viene scritto alcun errore nel log
if ! command -v parallel >/dev/null 2>&1; then
	echo "$(date +'%Y-%m-%d %H:%M:%S'): ERROR GNU parallel non installato" >> "$debugFileName"
	exit 1
fi

rsyncBySSH()
{
	local rsyncSource=$1
	local rsyncDest=$2
	local serversToBeSynched=$3

	MAX_PARALLEL=5				# Max sincronizzazioni in parallelo
	BW_LIMIT=50000  			# Banda limite per ogni rsync (KB/s), opzionale
	timeoutRsyncCommand=25s

	#--mkpath (rsync >= 3.2.3, sia locale che remoto): crea nel server destinazione le directory mancanti di rsyncDest
	#	(es. /var/mms/storage/MMSRepository/MMSLive/6 nel caso di server appena istallato), altrimenti rsync fallirebbe

	#NON usare --inplace/--partial: con --inplace rsync riscrive (e tronca) lo stesso inode che nginx sta servendo ai client
	#	causando nel delivery l'errore nginx "pread() read only X of Y". Senza --inplace rsync scrive su un file temporaneo
	#	e poi fa un rename atomico: nginx continua a leggere il vecchio inode completo e i nuovi client ricevono quello nuovo

	#Poichè i files vengono trasferiti nei server definiti sotto in parallelo, 
	#il tempo totale necessario non è la somma dei tempi di ogni server ma è dato dal server
	#che impiega piu tempo

	#se non esiste il file ~/.ssh/known_hosts, lo creo e lo pre-popolo per evitare messaggi tipo
	#Warning: Permanently added '[91.222.174.119]:9255' (ED25519) to the list of known hosts.
	KNOWN="$HOME/.ssh/known_hosts"
	if [[ ! -f "$KNOWN" ]]; then
		mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
		: > "$KNOWN"; chmod 600 "$KNOWN"

		for H in $serversToBeSynched; do
  		k=$(ssh-keyscan -p 9255 -T 5 "$H" 2>/dev/null) || continue
  		# riscrive l’host iniziale in formato "[host]:9255 ..."
  		printf '[%s]:9255 %s\n' "$H" "${k#* }" >> "$KNOWN"
		done
		# verifica:
		# ssh-keygen -F "[91.222.174.119]:9255"
	fi

	identityFile=~/ssh-keys/hetzner-mms-key.pem
	if [[ ! -f "$identityFile" ]]; then
		end=$(date +%s%3N)
		totalElapsed=$((end-start))
		echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @ERROR@ @$eventName@ @$channelDirectory@ @$fileName@ @$elapsedCopyInMilliSecs@ @$totalElapsed@ identity files does not exist ($identityFile)" >> $debugFileName

		exit 1
	fi

	#Directory per i socket di controllo SSH (multiplexing): riusa la stessa connessione SSH già autenticata
	#tra il pass .ts e il pass .m3u8, e tra eventi consecutivi verso lo stesso server, evitando di rifare
	#l'handshake TCP/SSH ad ogni chiamata (handshake che, sotto rete congestionata, può da solo esaurire il timeout)
	CM_DIR="$HOME/.ssh/cm"
	mkdir -p "$CM_DIR"; chmod 700 "$CM_DIR"

	#e' impoetante questo formato perchè viene usato da servicesStatusLibrary.sh (mms_incrontab_check_rsync)
	sDate=$(date +'%Y-%m-%d %H:%M:%S')
	if [ $debug_rsync -eq 1 ]
	then
		#Warning: Permanently added '[116.202.53.105]:9255' (ED25519) to the list of known hosts.
		#Warning: Permanently added '[194.42.206.8]:9255' (ED25519) to the list of known hosts.
		#Le variabili esportate vengono ereditate dai processi figli dello script (parallel, rsync)
		export timeoutRsyncCommand rsyncSource rsyncDest BW_LIMIT debugFileName pid fileName sDate identityFile CM_DIR
		parallel --env timeoutRsyncCommand --env rsyncSource --env rsyncDest --env BW_LIMIT --env debugFileName --env pid --env fileName --env sDate --env identityFile --env CM_DIR --jobs "$MAX_PARALLEL" --bar --halt now,fail=1 \
		'{
			SSH_OPTS="-p 9255 -i $identityFile -o UserKnownHostsFile=~/.ssh/known_hosts -o StrictHostKeyChecking=yes -o ControlMaster=auto -o ControlPersist=120s -o ControlPath=$CM_DIR/%h-%p.sock"
			echo "@$(date)-$pid ({})@: @$fileName@ @INFO@ Inizio sincronizzazione...$rsyncDest" >> $debugFileName
			#Il parametro --timeout di rsync indica il tempo massimo (in secondi) di inattività sulla connessione di rete
			#	(se per più di SECONDS secondi non passa alcun dato sulla connessione), non la durata totale del comando
			# 1. Sincronizza solo i file .ts
			timeout $timeoutRsyncCommand rsync -e "ssh $SSH_OPTS" \
				--archive --progress --verbose --omit-dir-times --mkpath --timeout=15 --bwlimit=$BW_LIMIT \
    				--include "*/" --include "*.ts" --exclude "*" \
    				"$rsyncSource" mms@{}:$rsyncDest
			status_ts=$?
			if [[ $status_ts -eq 0 ]]; then
				# 2. Sincronizza solo il file .m3u8
				timeout $timeoutRsyncCommand rsync -e "ssh $SSH_OPTS" \
					--archive --progress --verbose --omit-dir-times --mkpath --timeout=15 --bwlimit=$BW_LIMIT \
			  		--include "*/" --include "*.m3u8" --exclude "*" \
    					"$rsyncSource" mms@{}:$rsyncDest
				status_m3u8=$?
				if [[ $status_m3u8 -ne 0 ]]; then
					#La string "RSYNC ERROR ($fileName)" viene usato in servicesStatusLibrary.sh per il suo monitoring
					echo "@$sDate-$pid ({})@: @ERROR@ @$fileName@ rsync failed (m3u8) exited with status_m3u8: @$status_m3u8@ (124: timeout)" >> $debugFileName
				fi
			else
				echo "@$sDate-$pid ({})@: @ERROR@ @$fileName@ rsync failed (ts) exited with status_ts: @$status_ts@ (124: timeout)" >> $debugFileName
			fi
		} >> $debugFileName 2>&1' \
		::: $serversToBeSynched
	else
		#Le variabili esportate vengono ereditate dai processi figli dello script (parallel, rsync)
		export timeoutRsyncCommand rsyncSource rsyncDest BW_LIMIT debugFileName pid fileName sDate identityFile CM_DIR
		parallel --env timeoutRsyncCommand --env rsyncSource --env rsyncDest --env BW_LIMIT --env debugFileName --env pid --env fileName --env sDate --env identityFile --env CM_DIR --jobs "$MAX_PARALLEL" --bar --halt now,fail=1 \
		'{
			SSH_OPTS="-p 9255 -i $identityFile -o UserKnownHostsFile=~/.ssh/known_hosts -o StrictHostKeyChecking=yes -o ControlMaster=auto -o ControlPersist=120s -o ControlPath=$CM_DIR/%h-%p.sock"
			#Il parametro --timeout di rsync indica il tempo massimo (in secondi) di inattività sulla connessione di rete
			#	(se per più di SECONDS secondi non passa alcun dato sulla connessione), non la durata totale del comando
			# 1. Sincronizza solo i file .ts
			timeout $timeoutRsyncCommand rsync -e "ssh $SSH_OPTS" \
				--archive --omit-dir-times --mkpath --timeout=15 --bwlimit=$BW_LIMIT \
    				--include "*/" --include "*.ts" --exclude "*" \
				$rsyncSource mms@{}:$rsyncDest
			status_ts=$?
			if [[ $status_ts -eq 0 ]]; then
				# 2. Sincronizza solo il file .m3u8
				timeout $timeoutRsyncCommand rsync -e "ssh $SSH_OPTS" \
					--archive --omit-dir-times --mkpath --timeout=15 --bwlimit=$BW_LIMIT \
				  	--include "*/" --include "*.m3u8" --exclude "*" \
					$rsyncSource mms@{}:$rsyncDest
				status_m3u8=$?
				if [[ $status_m3u8 -ne 0 ]]; then
					#La string "RSYNC ERROR ($fileName)" viene usato in servicesStatusLibrary.sh per il suo monitoring
					echo "@$sDate-$pid ({})@: @ERROR@ @$fileName@ rsync failed (m3u8) exited with status_m3u8: @$status_m3u8@ (124: timeout)" >> $debugFileName
				fi
			else
				echo "@$sDate-$pid ({})@: @ERROR@ @$fileName@ rsync failed (ts) exited with status_ts: @$status_ts@ (124: timeout)" >> $debugFileName
			fi
		} >> $debugFileName 2>&1' \
		::: $serversToBeSynched
	fi
}

#sincronizza un singolo server tramite rsyncd: prima i .ts (tsSource), poi il .m3u8 (m3u8Source)
#Usa le variabili esportate da rsyncByRSYNCD perchè viene eseguita anche come processo figlio di parallel (export -f)
syncServerByRSYNCD()
{
	local server=$1

	local verboseOptions=""
	if [ "$debug_rsync" -eq 1 ]
	then
		verboseOptions="--progress --verbose"
		echo "@$(date)-$pid ($server)@: @$fileName@ @INFO@ Inizio sincronizzazione...$rsyncDest" >> $debugFileName
	fi

	#Il parametro --timeout di rsync indica il tempo massimo (in secondi) di inattività sulla connessione di rete
	#	(se per più di SECONDS secondi non passa alcun dato sulla connessione), non la durata totale del comando
	# 1. Sincronizza solo i file .ts
	timeout $timeoutRsyncCommand rsync $verboseOptions \
		--archive --omit-dir-times --mkpath --timeout=15 \
		--include "*/" --include "*.ts" --exclude "*" \
		"$tsSource" "rsync://$server/mmsdata$rsyncDest"
	local status_ts=$?
	#24 (some files vanished before they could be transferred): i .ts vengono presi dalla directory live
	#	e alcuni possono essere cancellati durante il trasferimento (es. dal find di pulizia), non è un errore
	if [[ $status_ts -eq 0 || $status_ts -eq 24 ]]; then
		# 2. Sincronizza solo il file .m3u8
		timeout $timeoutRsyncCommand rsync $verboseOptions \
			--archive --omit-dir-times --mkpath --timeout=15 \
			--include "*/" --include "*.m3u8" --exclude "*" \
			"$m3u8Source" "rsync://$server/mmsdata$rsyncDest"
		local status_m3u8=$?
		if [[ $status_m3u8 -ne 0 ]]; then
			#La string "RSYNC ERROR ($fileName)" viene usato in servicesStatusLibrary.sh per il suo monitoring
			echo "@$sDate-$pid ($server)@: @ERROR@ @$fileName@ rsync failed (m3u8) exited with status_m3u8: @$status_m3u8@ (124: timeout)" >> $debugFileName
		fi
	else
		echo "@$sDate-$pid ($server)@: @ERROR@ @$fileName@ rsync failed (ts) exited with status_ts: @$status_ts@ (124: timeout)" >> $debugFileName
	fi
}

rsyncByRSYNCD()
{
	local tsSource=$1
	local m3u8Source=$2
	local rsyncDest=$3
	local serversToBeSynched=$4

	MAX_PARALLEL=5				# Max sincronizzazioni in parallelo
	timeoutRsyncCommand=25s

	#--mkpath (rsync >= 3.2.3, sia locale che rsyncd remoto): crea, sotto il path del modulo mmsdata, le directory mancanti
	#	di rsyncDest (es. /6 nel caso di server appena istallato), altrimenti rsync fallirebbe

	#NON usare --inplace/--partial (vedi commento in rsyncBySSH)

	#Poichè i files vengono trasferiti nei server definiti sotto in parallelo, 
	#il tempo totale necessario non è la somma dei tempi di ogni server ma è dato dal server
	#che impiega piu tempo

	#e' impoetante questo formato perchè viene usato da servicesStatusLibrary.sh (mms_incrontab_check_rsync)
	sDate=$(date +'%Y-%m-%d %H:%M:%S')

	#Le variabili esportate vengono ereditate dai processi figli dello script (parallel, bash, rsync)
	export timeoutRsyncCommand tsSource m3u8Source rsyncDest debugFileName pid fileName sDate debug_rsync
	export -f syncServerByRSYNCD

	local servers
	read -ra servers <<< "$serversToBeSynched"
	if [[ ${#servers[@]} -eq 1 ]]
	then
		#un solo server: evitiamo parallel (script perl, avvio costoso ad ogni evento)
		syncServerByRSYNCD "${servers[0]}" >> $debugFileName 2>&1
	else
		#-q: parallel non deve reinterpretare il comando, altrimenti la stringa di bash -c verrebbe spezzata
		parallel -q --jobs "$MAX_PARALLEL" --bar --halt now,fail=1 \
			bash -c 'syncServerByRSYNCD "$1" >> "$debugFileName" 2>&1' _ {} \
			::: "${servers[@]}"
	fi
}


#Caso (1). Nel caso di un encoder che genera HLS, abbiamo:
#IN_MOVED_TO per i file .m3u8
#IN_MODIFY per i files .ts e .m3u8.tmp
#IN_DELETE per i file .ts
#IN_MOVED_FROM per i files .m3u8.tmp
#IN_CREATE per i files .m3u8.tmp e .ts
#we synchronize when .m3u8 is changed (IN_MOVED_TO)
#Caso (2). Nel caso invece in cui siamo nello scenario in cui un externalDelivery riceve i files dall'encoder (tramite rsync) e deve replicarli
#su un altro storage, in questo caso è sufficiente che il file .m3u8 sia cambiato (IN_MOVED_TO: rsync scrive un temporaneo e poi fa rename).
#	Gli IN_MOVED_TO dei .ts non devono avviare la sincronizzazione, altrimenti avremmo una sincronizzazione per ogni .ts ricevuto
if [[ "$fileName" == *.m3u8 ]]
then
	#Per evitare che lo script venga eseguito piu volte per la stessa directory
	# Lock file specifico per la directory
	channelDirectoryMd5sum=$(echo "$channelDirectory" | md5sum | cut -d' ' -f1)
	LOCKFILE="/tmp/hls_sync_$channelDirectoryMd5sum.lock"
	# Apre il file "$LOCKFILE" in scrittura e gli associa il file descriptor 200
	exec 200>"$LOCKFILE"
	#flock applica un lock esclusivo (non condiviso) al file aperto con FD 200
	#-n significa “non aspettare”: se il file è già lockato da un altro processo, esci subito
	#|| exit 1: se il lock non riesce, lo script esce con errore 1
	#Il lock viene rilasciato automaticamente
	# - quando lo script termina, perché la shell chiude tutti i file descriptor aperti, incluso il 200.
	# - oppure quando chiudi esplicitamente quel fd con exec 200>&-
	#La string "Lock attivo ($fileName)" viene usato in servicesStatusLibrary.sh per il suo monitoring
	flock -n 200 || {
		end=$(date +%s%3N)
		totalElapsed=$((end-start))
		echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @ERROR@ @$eventName@ @$channelDirectory@ @$fileName@ @$elapsedCopyInMilliSecs@ @$totalElapsed@ Lock attivo ($LOCKFILE), skip" >> $debugFileName

		exit 1
	}

	#Example of events using debug:
	#IN_CREATE --> 1258481.ts (/var/mms/storage/MMSRepository/MMSLive/1/1258)
	#IN_MODIFY --> 1258481.ts (/var/mms/storage/MMSRepository/MMSLive/1/1258)
	#IN_MODIFY --> 1258481.ts (/var/mms/storage/MMSRepository/MMSLive/1/1258)
	#IN_MODIFY --> 1258481.ts (/var/mms/storage/MMSRepository/MMSLive/1/1258)
	#temporary file: IN_CREATE --> 1258.m3u8.tmp
	#temporary file: IN_MODIFY --> 1258.m3u8.tmp
	#temporary file: IN_MOVED_FROM --> 1258.m3u8.tmp
	#IN_MOVED_TO --> 1258.m3u8 (/var/mms/storage/MMSRepository/MMSLive/1/1258)


	#invece di sincronizzare una directory che cambia in continuazione, congeliamo la directory prima di sincronizzarla
	snapshotDirectory=$channelDirectory.$channelDirectoryMd5sum
	startCopy=$(date +%s%3N)
	if [[ -n "${serversToBeSynchedByRsyncOnSsh:-}" ]]; then
		#Caso (1) encoder: ffmpeg scrive i .ts direttamente nella directory, congeliamo tutta la directory
		#cp -r $channelDirectory $channelDirectory.$channelDirectoryMd5sum
		#rsync -a per preservare timestamp, permessi, ownership, ... per evitare che i file siano “modificati” e li risincronizza anche se il contenuto è identico
		#--ignore-missing-args perchè durante la sincronizzazione alcuni file presenti all’inizio nel sorgente sono scomparsi (cancellati o sovrascritti) prima che rsync riuscisse a copiarli
		# 	Questo è normale nello streaming live
		rsync -a --ignore-missing-args $channelDirectory/ $snapshotDirectory/
		status_copy=$?
	else
		#Caso (2) externalDelivery: i .ts arrivano già completi (rsync scrive un temporaneo e poi fa rename) e prima del .m3u8
		#	che li referenzia, per cui congeliamo solo il .m3u8. Copiare tutta la directory significherebbe copiare ad ogni evento
		#	tutti i .ts presenti (fino alla pulizia del find), con un carico di I/O enorme quando i canali sono tanti.
		#	Il .m3u8 va congelato perchè, se ne arrivasse uno nuovo tra il passo dei .ts e quello del .m3u8, il server destinazione
		#	riceverebbe un .m3u8 che referenzia un .ts non ancora trasferito (404 per i client)
		mkdir -p $snapshotDirectory && cp -p $channelDirectory/*.m3u8 $snapshotDirectory/
		status_copy=$?
	fi
	endCopy=$(date +%s%3N)
	if [[ $status_copy -ne 0 ]]; then
		end=$(date +%s%3N)
		totalElapsed=$((end-start))
		echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @ERROR@ @$eventName@ @$channelDirectory@ @$fileName@ @$elapsedCopyInMilliSecs@ @$totalElapsed@ copy failed ($fileName) per $channelDirectory -> $channelDirectory.$channelDirectoryMd5sum" >> $debugFileName

		exit 1
	fi
	elapsedCopyInMilliSecs=$((endCopy-startCopy))

	#indica che la variabile esiste e non è empty
	#if [ -n "${MMS_EXTERNAL_DELIVERY_SERVERS_TOBESYNCHED_BY_RSYNCONSSH:-}" ]; then
	if [[ -n "${serversToBeSynchedByRsyncOnSsh:-}" ]]; then
		#sincronizziamo i server MMS_RSYNC_EXTERNAL_DELIVERY_SERVERS tramite rsync su ssh

		#serversToBeSynched="$MMS_EXTERNAL_DELIVERY_SERVERS_TOBESYNCHED_BY_RSYNCONSSH"
		echo "rsync start (on ssh): $serversToBeSynchedByRsyncOnSsh" >> $debugFileName

		#in questo caso sincronizziamo i contenuti delle due directory e non le directory stesse, per cui serve / alla fine
		rsyncSource=$channelDirectory.$channelDirectoryMd5sum/
		rsyncDest=$channelDirectory/

		#rsyncBySSH "$rsyncSource" "$rsyncDest" "$serversToBeSynched"
		rsyncBySSH "$rsyncSource" "$rsyncDest" "$serversToBeSynchedByRsyncOnSsh"
	fi

	#indica che la variabile esiste e non è empty
	if [ -n "${MMS_EXTERNAL_DELIVERY_SERVERS_TOBESYNCHED_BY_RSYNCD:-}" ]; then
		#sincronizziamo i server tramite rsyncd senza alcuna crittografia (servers su rete interna/protetta)

		serversToBeSynched="$MMS_EXTERNAL_DELIVERY_SERVERS_TOBESYNCHED_BY_RSYNCD"
		echo "rsync start (daemon): $serversToBeSynched" >> $debugFileName

		#in questo caso sincronizziamo i contenuti delle due directory e non le directory stesse, per cui serve / alla fine
		#i .ts vengono presi dalla directory live, il .m3u8 dallo snapshot (vedi sopra)
		tsSource=$channelDirectory/
		m3u8Source=$snapshotDirectory/
		#channelDirectory è qualcosa tipo /var/mms/storage/MMSRepository/MMSLive/6/5297
		#Poiche in /etc/rsyncd.conf, path è /mnt/mmsStorage-1/MMSLive, rsyncDest deve essere del tipo /6/5297
		#Il comando sotto dice: Rimuove dall’inizio della stringa channelDirectory tutto ciò che viene prima (e incluso) */MMSLive
		rsyncDest="${channelDirectory#*/MMSLive}"

		rsyncByRSYNCD "$tsSource" "$m3u8Source" "$rsyncDest" "$serversToBeSynched"
	fi
	rm -rf $channelDirectory.$channelDirectoryMd5sum

	end=$(date +%s%3N)
	totalElapsed=$((end-start))
	echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @INFO@ @$eventName@ @$channelDirectory@ @$fileName@ @$elapsedCopyInMilliSecs@ @$totalElapsed@" >> $debugFileName
else
	if [ $debug_event -eq 1 ]
	then
		end=$(date +%s%3N)
		totalElapsed=$((end-start))
		echo "@$(date +'%Y-%m-%d %H:%M:%S')-$pid@ @INFO@ @$eventName@ @$channelDirectory@ @$fileName@ @$elapsedCopyInMilliSecs@ @$totalElapsed@" >> $debugFileName
	fi
fi

