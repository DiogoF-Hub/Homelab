# System-wide proxy settings for interactive shells

export http_proxy="http://192.168.55.2:3128"
export https_proxy="http://192.168.55.2:3128"

export HTTP_PROXY="$http_proxy"
export HTTPS_PROXY="$https_proxy"

export no_proxy="localhost,127.0.0.1,0.0.0.0,::1,192.168.50.3,vaultwarden-home,crowdsec,bunkerweb,vaultwarden"
export NO_PROXY="$no_proxy"
