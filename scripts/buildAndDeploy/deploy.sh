#!/bin/bash

# Installa su un server un pacchetto compilato da build.sh:
#	- MMS: il codice locale compilato da build.sh <ubuntu version> (<project root>/../target/ubuntu-<version>/local/install)
#	- gli altri pacchetti: presi dall'immagine catramms-build:ubuntu-<version>
#
# usage: deploy.sh <package: ffmpeg | ImageMagick | libpqxx | MMS | aws-sdk-cpp | opencv> <server> [<ubuntu version> (default: 24.04)]
#	- <server> è la destinazione ssh (host, user@host oppure alias di ~/.ssh/config)
#
# Il pacchetto viene copiato in /opt/mms/<package>-<version> e il link /opt/mms/<package> viene spostato
# sulla nuova versione (mmsEnv.sh e gli script dei servizi usano /opt/mms/MMS, /opt/mms/ffmpeg,
# /opt/mms/ImageMagick e /opt/mms/libpqxx).
# La copia viene fatta prima di fermare i servizi: la nuova directory non è ancora usata e
# il fermo dei servizi dura solo il tempo dello spostamento del link.
# I pacchetti senza versione (aws-sdk-cpp, opencv) vengono copiati in /opt/mms/<package>.new e, a servizi fermi,
# sostituiscono /opt/mms/<package>; la directory precedente viene mantenuta in /opt/mms/<package>.old
# Per MMS viene chiesto se fare prima una nuova release: incremento della versione in version.txt,
# commit (git commit -a), tag, push e build.sh (incrementale: vengono ricompilati solo i files modificati).
# Sull'host il pacchetto viene estratto in <project root>/../target/deploy/ubuntu-<version>/<package>-<version>

set -e

if [ $# -ne 3 ]
then
	echo "$(date): usage $0 <package, i.e.: ffmpeg | ImageMagick | libpqxx | nginx | MMS | aws-sdk-cpp | opencv> <server> <ubuntu version, i.e.: 24.04 | 26.04>"

	exit 1
fi

package=$1
server=$2
ubuntuVersion=$3

# directory del pacchetto all'interno dell'immagine
case "$package" in
	MMS)
		# non è nell'immagine: viene preso dall'installazione di build.sh (mmsInstallDir)
		;;
	ffmpeg)
		imageDir=/deploy/ffmpeg
		;;
	ImageMagick)
		imageDir=/deploy/ImageMagick
		;;
	libpqxx)
		imageDir=/deploy/libpqxx
		;;
	aws-sdk-cpp)
		imageDir=/deploy/aws-sdk-cpp
		;;
	opencv)
		imageDir=/deploy/opencv
		;;
	nginx)
		# deps/nginx.sh compila nginx con --prefix=/opt/mms/nginx (il prefix è il path usato sul server, non $DEPLOY_DIR)
		imageDir=/opt/mms/nginx
		;;
	*)
		echo "$(date): package not supported: $package"

		exit 1
		;;
esac

scriptDir=$(cd "$(dirname "$0")" && pwd)
projectDir=$(cd "$scriptDir/../.." && pwd)
imageName="catramms-build:ubuntu-$ubuntuVersion"
# come in build.sh: l'immagine è linux/amd64 (i server di produzione sono x86_64)
platform="linux/amd64"
remoteDir=/opt/mms
# versioni precedenti del pacchetto che vengono mantenute sul server (oltre a quella installata)
previousVersionsToKeep=3

mkdir -p "$projectDir/../target/deploy/ubuntu-$ubuntuVersion"
localDir=$(cd "$projectDir/../target/deploy/ubuntu-$ubuntuVersion" && pwd)
# installazione del codice locale fatta da build.sh <ubuntu version> (senza branch)
mmsInstallDir="$projectDir/../target/ubuntu-$ubuntuVersion/local/install"

extractDir="$localDir/$package"
rm -rf "$extractDir"
if [ "$package" == "MMS" ]
then
	if [ ! -f "$mmsInstallDir/version.txt" ]
	then
		echo "$(date): $mmsInstallDir not found, run first build.sh $ubuntuVersion"

		exit 1
	fi

	echo "$(date): copying $mmsInstallDir to $extractDir"
	cp -a "$mmsInstallDir" "$extractDir"
else
	if ! docker image inspect "$imageName" > /dev/null 2>&1
	then
		echo "$(date): docker image $imageName not found, run first build.sh $ubuntuVersion"

		exit 1
	fi

	# il pacchetto viene copiato dall'immagine tramite un container creato e non avviato
	containerId=$(docker create --platform "$platform" "$imageName")
	trap 'docker rm "$containerId" > /dev/null' EXIT
	echo "$(date): extracting $imageDir from $imageName to $extractDir"
	docker cp "$containerId:$imageDir" "$extractDir"
fi

# nginx già installato: /opt/mms/nginx sul server contiene anche la configurazione (link a MMS/conf/nginx.conf,
# sites-enabled, snippets, certificati), il link logs e le directory temporanee (vedi installServer.sh),
# per cui viene sostituito solo l'eseguibile (il precedente viene mantenuto in sbin/nginx.old).
# Prima installazione (installServer.sh): viene copiata tutta la directory (logica generale sotto)
if [ "$package" == "nginx" ] && ssh "$server" test -x "$remoteDir/nginx/sbin/nginx"
then
	echo "$(date): copying nginx executable to $server:$remoteDir/nginx/sbin/nginx.new"
	rsync -a "$extractDir/sbin/nginx" "$server:$remoteDir/nginx/sbin/nginx.new"

	echo "$(date): installing nginx executable on $server"
	ssh "$server" bash -s -- "$remoteDir" << 'EOF'
set -e

sbinDir=$1/nginx/sbin

# verifica che il nuovo eseguibile parta (es. librerie mancanti) prima di sostituire quello attuale
"$sbinDir/nginx.new" -V

cp -p "$sbinDir/nginx" "$sbinDir/nginx.old"
mv "$sbinDir/nginx.new" "$sbinDir/nginx"
EOF

	echo "$(date): deploy of nginx on $server completed, restart nginx to use the new executable (previous one in $remoteDir/nginx/sbin/nginx.old)"

	exit 0
fi

# versioned: 1 se il pacchetto viene installato in /opt/mms/<package>-<version> con il link /opt/mms/<package>
versioned=1
if [ "$package" == "MMS" ]
then
	# version.txt viene installato da CMakeLists.txt
	version=$(tr -d '[:space:]' < "$extractDir/version.txt")
elif [ "$package" == "ffmpeg" ]
then
	version=$(sed -n 's/^#define FFMPEG_VERSION "\(.*\)"$/\1/p' "$extractDir/include/libavutil/ffversion.h")
elif [ "$package" == "ImageMagick" ]
then
	# versione completa, es. 7.1.2-34: MagickLibVersionText (7.1.2) + MagickLibAddendum (-34)
	versionHeader="$extractDir/include/ImageMagick-7/MagickCore/version.h"
	versionText=$(sed -n 's/^#[[:space:]]*define[[:space:]]*MagickLibVersionText[[:space:]]*"\(.*\)"$/\1/p' "$versionHeader")
	versionAddendum=$(sed -n 's/^#[[:space:]]*define[[:space:]]*MagickLibAddendum[[:space:]]*"\(.*\)"$/\1/p' "$versionHeader")
	# senza MagickLibVersionText la versione resta vuota (e lo script si ferma più sotto)
	version=${versionText:+$versionText$versionAddendum}
elif [ "$package" == "libpqxx" ]
then
	version=$(sed -n 's/^#[[:space:]]*define[[:space:]]*PQXX_VERSION[[:space:]]*"\(.*\)"$/\1/p' "$extractDir/include/pqxx/version.hxx")
else
	versioned=0
fi

if [ $versioned -eq 1 ]
then
	if [ -z "$version" ]
	then
		echo "$(date): version of $package not found"

		exit 1
	fi

	packageDir="$package-$version"
	rm -rf "$localDir/$packageDir"
	mv "$extractDir" "$localDir/$packageDir"
	localPackageDir="$localDir/$packageDir"
	# la directory definitiva viene copiata direttamente: non è ancora usata dai servizi
	remotePackageDir="$packageDir"
else
	packageDir="$package"
	localPackageDir="$extractDir"
	# /opt/mms/<package> è usata dai servizi: viene sostituita solo a servizi fermi
	remotePackageDir="$package.new"
fi
#echo "$(date): local installation in $localPackageDir"

echo "$(date): copying $packageDir ($localPackageDir) to $server:$remoteDir/$remotePackageDir"
rsync -a --delete "$localPackageDir/" "$server:$remoteDir/$remotePackageDir/"

echo "$(date): installing $packageDir on $server"
ssh "$server" bash -s -- "$remoteDir" "$package" "$packageDir" "$previousVersionsToKeep" "$versioned" << 'EOF'
set -e

remoteDir=$1
package=$2
packageDir=$3
previousVersionsToKeep=$4
versioned=$5

# lo stdin di questa shell è lo script stesso (bash -s): i comandi non devono leggerlo, quindi < /dev/null
# su alcuni server (es. quelli di tipo integration) gli script mms*ALL.sh non esistono: in quel caso lo stop/start viene saltato
stopAll()
{
	if [ ! -x ~/mmsStopALL.sh ]
	then
		echo "$HOME/mmsStopALL.sh not found, skipped"

		return 0
	fi

	~/mmsStopALL.sh < /dev/null
}

# i servizi avviati ereditano stdout/stderr: se fossero quelli della sessione ssh, ssh non terminerebbe finchè
# i servizi sono attivi (ed i loro messaggi, es. un crash, finirebbero nell'output del deploy).
# L'output di mmsStartALL.sh viene quindi scritto in un file e poi mostrato
startAll()
{
	local startLog=~/mmsStartALL.log
	local startStatus=0

	if [ ! -x ~/mmsStartALL.sh ]
	then
		echo "$HOME/mmsStartALL.sh not found, skipped"

		return 0
	fi

	~/mmsStartALL.sh < /dev/null > "$startLog" 2>&1 || startStatus=$?
	cat "$startLog"

	return $startStatus
}

if [ $versioned -eq 0 ]
then
	echo ""
	echo "------------------------------------------------------------------------------------------------------------------------------------------"
	echo "mmsStopALL.sh"
	stopAll

	echo ""
	echo "------------------------------------------------------------------------------------------------------------------------------------------"
	echo "replace $remoteDir/$package (previous one in $remoteDir/$package.old)"
	rm -rf "${remoteDir:?}/$package.old"
	if [ -e "$remoteDir/$package" ]
	then
		mv "$remoteDir/$package" "$remoteDir/$package.old"
	fi
	mv "$remoteDir/$package.new" "$remoteDir/$package"

	echo ""
	echo "------------------------------------------------------------------------------------------------------------------------------------------"
	echo "mmsStartALL.sh"
	startAll

	exit 0
fi

# se /opt/mms/<package> fosse una directory (e non un link) ln -sfn creerebbe il link al suo interno
if [ -e "$remoteDir/$package" -a ! -L "$remoteDir/$package" ]
then
	echo "$(date): $remoteDir/$package is not a symbolic link, move it manually (i.e.: mv $remoteDir/$package $remoteDir/$package-old)"

	exit 1
fi

echo ""
echo "------------------------------------------------------------------------------------------------------------------------------------------"
echo "mmsStopALL.sh"
stopAll

echo ""
echo "------------------------------------------------------------------------------------------------------------------------------------------"
echo "ln -sfn $packageDir $remoteDir/$package"
ln -sfn "$packageDir" "$remoteDir/$package"

echo ""
echo "------------------------------------------------------------------------------------------------------------------------------------------"
echo "mmsStartALL.sh"
startAll

# vengono mantenute le ultime $previousVersionsToKeep versioni precedenti (ordinate per numero di versione).
# -type d esclude i link (es. /opt/mms/MMS) e i vecchi pacchetti MMS-<version>.tar.gz
echo ""
echo "------------------------------------------------------------------------------------------------------------------------------------------"
echo "remove previous versions of $package (keeping the last $previousVersionsToKeep)"
find "$remoteDir" -mindepth 1 -maxdepth 1 -type d -name "$package-[0-9]*" ! -name "$packageDir" -printf '%f\n' \
	| sort -V | head -n -"$previousVersionsToKeep" \
	| while read -r previousPackageDir
	do
		echo "rm -rf $remoteDir/$previousPackageDir"
		rm -rf "${remoteDir:?}/$previousPackageDir"
	done
EOF

echo "$(date): deploy of $packageDir on $server completed"
