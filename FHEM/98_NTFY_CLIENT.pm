=head1 NAME

NTFY_CLIENT - client for ntfy.sh based servers

=head1 LICENSE AND COPYRIGHT

Copyright (C) 2024 by Dominik Meyer

This program is free software: you can redistribute it and/or modify it under the terms of the 
GNU General Public License as published by the Free Software Foundation, either version 3 of the 
License, or (at your option) any later version.

This module is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even 
the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. 
See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with this program. 
If not, see <https://www.gnu.org/licenses/>.

=head1 DESCRIPTION

This module provides push notifications through the ntfy.sh service and
other compatible servers.

=head1 AUTHORS

Dominik Meyer <dmeyer@federationhq.de>

=cut

package main;

# enforce strict and warnings mode
use strict;
use warnings;

# required for sending and receiving data from ntfy.sh
use LWP::UserAgent;
use HTTP::Request;
use URI;
use JSON;
use Text::ParseWords;
use HttpUtils;
use FHEM::Text::Unicode qw(:ALL);
use Data::Dumper;

# some module wide constansts
my $MODULE_NAME="NTFY-CLIENT";
my $VERSION    = '0.0.2';

use constant {
    LOG_CRITICAL        => 0,
    LOG_ERROR           => 1,
    LOG_WARNING         => 2,
    LOG_SEND            => 3,
    LOG_RECEIVE         => 4,
    LOG_DEBUG           => 5,

    PRIO_MAX            => 5,
    PRIO_HIGH           => 4,
    PRIO_DEFAULT        => 3,
    PRIO_LOW            => 2,
    PRIO_MIN            => 1
};

# NTFY logging method
sub NTFY_LOG
{
  my $verbosity = shift;
  my $msg       = shift;

  Log3 $MODULE_NAME, $verbosity, $MODULE_NAME . ":" . $msg;
}

#
# Function to calculate the nfty auth token from a username
# and password/ password token
# 
# the username is allowed to be empty ("")
# the password/password token is mandatory
#
sub NFTY_Calc_Auth_Token
{
  my $password=shift;
  my $username=shift;;

  if (!$username)
  {
    $username="";
  }

  if (!$password)
  {
    NTFY_LOG(LOG_ERROR,"password required for NFTY_Calc_Auth_Token");
    return;
  }

  my $auth=encode_base64($username.":".$password, "");
  
  my $authString = encode_base64("Basic " . $auth, "");
  $authString =~ s/=//g;

  return $authString;
}

# initialize the NTFY Module
sub NTFY_CLIENT_Initialize
{
  my ($hash) = @_;
  
  $hash->{Match}      = "^NTFY:.*"; 
  $hash->{DefFn}      = 'NTFY_Define';
  $hash->{SetFn}      = 'NTFY_Set';
  $hash->{ReadFn}     = 'NTFY_Read';
  $hash->{AttrFn}     = 'NTFY_Attr';
  $hash->{ParseFn}    = 'NTFY_Parse';
  $hash->{DeleteFn}   = 'NTFY_Delete';
  $hash->{AttrList}   = "defaultTopic " .
                        "defaultPriority:max,high,default,low,min " .
                        "sslVerify:0,1 " .
                        "authMode:bearer,query " .
                        "retryCount " .
                        "failureThreshold " .
                        "timeout " .
                        "httpLoglevel " .
                        $readingFnAttributes;

}

sub NTFY_Define 
{
    my ($hash, $define) = @_;

    # ensure we have something to parse
    if (!$define)
    {
      warn("$MODULE_NAME: no module definition provided");
      NTFY_LOG(LOG_ERROR,"no module definition provided");
      return;
    }

    # parse parameters into array and hash
    my($params, $h) = parseParams($define);

    my $name                        = makeDeviceName($params->[0]);

    $hash->{NAME}                   = $name;
    $hash->{SERVER}                 = $params->[2];
    $hash->{VERSION}                = $VERSION;
    $hash->{USERNAME}               = $h->{user} || "";
    $hash->{helper}{PASSWORD}       = $h->{password};
    $hash->{sslargs}                = NTFY_Build_SSL_Args($hash);
    $modules{NTFY_CLIENT}{defptr}{$hash->{SERVER}} = $hash;

    readingsSingleUpdate($hash, "state", "passive",1);

    return;
}

sub NTFY_Get_Subscriptions
{
  my $hash = shift;
  my @subscriptions;

  for my $k (keys %{$modules{NTFY_TOPIC}{defptr}})
  {
    $k=~/^(.*)_(.*)$/;
    push(@subscriptions,$2);
  }

  return @subscriptions;
}

sub NTFY_Update_Subscriptions_Readings
{
    my $hash = shift;
    my @topics = NTFY_Get_Subscriptions($hash);

    readingsSingleUpdate($hash,"subscriptions", join(",", @topics),1);

}

sub NTFY_newSubscription
{
  my $hash  = shift;
  my $topic = shift;

  my $newDeviceName = makeDeviceName($hash->{NAME} . "_" . $topic);
  
  my $token;
  if ($hash->{helper}->{PASSWORD}) 
  {
    $token= NFTY_Calc_Auth_Token($hash->{helper}->{PASSWORD},$hash->{USERNAME});
    fhem("define $newDeviceName NTFY_TOPIC " . $hash->{SERVER} . " " . $token . " " . $topic);
  }
  else
  {
    fhem("define $newDeviceName NTFY_TOPIC " . $hash->{SERVER} . " " . $topic);
  }

  NTFY_Update_Subscriptions_Readings($hash);
}

#
# publish a message to all of its topics.
#
sub NTFY_Publish_Msg
{
  my $hash    = shift;
  my $msg     = shift;

  # do not dump the raw file content of local attachments into the log
  NTFY_LOG(LOG_DEBUG, Dumper($msg)) unless defined($msg->{attachfile});

  for my $topic (@{$msg->{topics}})
  {
    NTFY_HttpRequest($hash, $topic, $msg, 1);
  }
}

#
# build the http headers for a publish request.
#
# returns a list of two values:
#   (headerHashRef, urlSuffix)
# on error: (undef, errorMessage)
#
sub NTFY_Build_Auth_Header
{
  my $hash = shift;
  my $name = $hash->{NAME};

  my %header = ( 'Content-Type' => 'application/json' );

  my $password = $hash->{helper}->{PASSWORD};
  if (!defined($password) || length($password) == 0)
  {
    # no credentials configured -> publish anonymously
    return (\%header, "");
  }

  my $authMode = AttrVal($name, "authMode", "bearer");
  if ($authMode eq "query")
  {
    # legacy mode: send the token as a url query parameter
    my $token = NFTY_Calc_Auth_Token($password, $hash->{USERNAME});
    if (!$token)
    {
      return (undef, "no valid auth token could be created");
    }
    return (\%header, "?auth=" . $token);
  }

  # default: send the credentials in the Authorization header
  if (defined($hash->{USERNAME}) && length($hash->{USERNAME}) > 0)
  {
    # user/pass credentials -> basic auth
    $header{'Authorization'} =
      "Basic " . encode_base64($hash->{USERNAME} . ":" . $password, "");
  }
  else
  {
    # the password itself is an API token -> bearer auth
    $header{'Authorization'} = "Bearer " . $password;
  }

  return (\%header, "");
}

#
# build the sslargs for a request to the ntfy server.
# returns a (possibly empty) hash reference for HttpUtils.
#
sub NTFY_Build_SSL_Args
{
  my $hash = shift;
  my $name = $hash->{NAME};

  my %sslargs;
  if ($hash->{SERVER} =~ m{^https} && AttrVal($name, "sslVerify", 1))
  {
    if (eval "require IO::Socket::SSL")
    {
      $sslargs{SSL_verify_mode} = IO::Socket::SSL::SSL_VERIFY_PEER();
    }
    else
    {
      NTFY_LOG(LOG_ERROR,
               "sslVerify is on, but IO::Socket::SSL is not installed - " .
               "the server certificate will NOT be verified: $@");
    }
  }

  return (\%sslargs);
}

#
# send one publish request for one topic.
# $attempt is the retry counter, starting at 1.
#
sub NTFY_HttpRequest
{
  my $hash    = shift;
  my $topic   = shift;
  my $msg     = shift;
  my $attempt = shift;

  my $name   = $hash->{NAME};
  my $server = $hash->{SERVER};

  my $url = $server;
  $url .= "/" unless ($url =~ m{/$});

  my ($header, $info) = NTFY_Build_Auth_Header($hash);
  if (!$header)
  {
    # $info carries the error message
    NTFY_LOG(LOG_ERROR, "can not publish to topic '$topic': $info");
    readingsBeginUpdate($hash);
    readingsBulkUpdateIfChanged($hash, "lastError",
                                "publish to topic '$topic': $info");
    NTFY_RegisterFailure($hash, $topic);
    readingsEndUpdate($hash, 1);
    return;
  }
  $url .= $info;

  my $data;
  if (defined($msg->{attachfile}))
  {
    # local file attachment: the file content is sent as the raw
    # request body, the message metadata as http headers.
    # the body IS the attachment, so no message text can be sent.
    $url .= $topic;
    delete $header->{'Content-Type'};
    $header->{'Filename'} = $msg->{attachfilename};
    $header->{'Title'}    = $msg->{title}    if $msg->{title};
    $header->{'Priority'} = int($msg->{priority});
    $header->{'Tags'}     = join(" ", @{$msg->{keywords}})
      if ($msg->{keywords} && @{$msg->{keywords}});
    $header->{'Click'}    = $msg->{click}    if $msg->{click};
    $header->{'Icon'}     = $msg->{icon}     if $msg->{icon};
    $header->{'Markdown'} = $msg->{markdown} if defined($msg->{markdown});
    $header->{'Delay'}    = $msg->{delay}    if $msg->{delay};
    $header->{'Actions'}  = join(",", map { join(":",
                         $_->{action}{type}, $_->{action}{label},
                         $_->{action}{value}) }
      @{$msg->{actions}}) if ($msg->{actions} && @{$msg->{actions}});
    $data = $msg->{attachfile};

    NTFY_LOG(LOG_DEBUG, "publish to topic '$topic' with local file " .
                       "attachment '$msg->{attachfilename}'");
  }
  else
  {
    my $message = {
      topic   => $topic,
      message => $msg->{text},
    };

    if ($msg->{title})
    {
      $message->{title} = $msg->{title};
    }

    if ($msg->{priority})
    {
      $message->{priority} = int($msg->{priority});
    }

    if ($msg->{keywords} && @{$msg->{keywords}})
    {
      $message->{tags} = $msg->{keywords};
    }

    if ($msg->{click})
    {
      $message->{click} = $msg->{click};
    }

    if ($msg->{icon})
    {
      $message->{icon} = $msg->{icon};
    }

    if ($msg->{actions} && @{$msg->{actions}})
    {
      $message->{actions} = $msg->{actions};
    }

    if (defined($msg->{markdown}))
    {
      $message->{markdown} = $msg->{markdown};
    }

    if ($msg->{delay})
    {
      $message->{delay} = $msg->{delay};
    }

    if ($msg->{attachments} && @{$msg->{attachments}})
    {
      $message->{attachments} = $msg->{attachments};
    }

    $data = to_json($message);
    NTFY_LOG(LOG_DEBUG, "publish to topic '$topic': $data");
  }

  my %param = (
    url         => $url,
    timeout     => AttrVal($name, "timeout", 5),
    hash        => $hash,
    method      => "POST",
    data        => $data,
    header      => $header,
    httpversion => "1.1",
    sslargs     => ($hash->{sslargs} || NTFY_Build_SSL_Args($hash)),
    hideurl     => 1,
    callback    => sub { NTFY_HandleHttpResponse($hash, $msg, $topic, $attempt, @_) },
  );

  HttpUtils_NonblockingGet(\%param);
}

#
# callback for the publish requests.
# verifies the http status, updates the readings and schedules a
# retry on transient failures.
#
sub NTFY_HandleHttpResponse
{
  my ($hash, $msg, $topic, $attempt, $param, $err, $data) = @_;
  my $name = $hash->{NAME};

  # the http status code is in the param hash, not in $err.
  # $err is empty even for 4xx/5xx responses, so the code must be
  # checked separately.
  my $code = $param->{code} // 0;

  NTFY_LOG(AttrVal($name, "httpLoglevel", 4),
           "HTTP response for topic '$topic' (attempt $attempt): $code" .
           ($err ne "" ? " error: $err" : "") .
           (defined($data) && length($data) ?
              " body: " . substr($data, 0, 200) : ""));

  # a successful publish needs both: no transport error AND a 2xx status
  my $success = ($err eq "" && $code >= 200 && $code < 300);

  readingsBeginUpdate($hash);
  readingsBulkUpdateIfChanged($hash, "lastHttpStatus", $code);

  if ($success)
  {
    NTFY_RegisterSuccess($hash, $msg, $data);
  }
  else
  {
    my $reason = $err ne ""
      ? ($code ? "$err (HTTP $code)" : $err)
      : "HTTP status $code";
    NTFY_LOG(LOG_WARNING,
             "publish to topic '$topic' failed (attempt $attempt): $reason");
    readingsBulkUpdateIfChanged($hash, "lastError",
                                "publish to topic '$topic': $reason");
    NTFY_RegisterFailure($hash, $topic);
  }

  readingsEndUpdate($hash, 1);

  unless ($success)
  {
    # only retry on transient failures: transport errors, 429 and 5xx.
    # 400/401/403/404 will not succeed when the same request is repeated.
    my $transient = ($err ne "") || ($code == 429) || ($code >= 500);
    my $retryCount = AttrVal($name, "retryCount", 3);

    if ($transient && $attempt < $retryCount)
    {
      my $delay = 2 ** ($attempt - 1);
      NTFY_LOG(LOG_WARNING,
               "retrying in ${delay}s (attempt " . ($attempt + 1) .
               " of " . $retryCount . ")");
      InternalTimer(gettimeofday() + $delay, sub {
        my ($info) = @_;
        # the device may have been deleted in the meantime
        return unless (exists($defs{$info->{hash}->{NAME}}));
        NTFY_HttpRequest($info->{hash}, $info->{topic}, $info->{msg},
                         $info->{attempt});
      }, { hash => $hash, topic => $topic, msg => $msg,
           attempt => $attempt + 1 });
    }
  }
}

#
# register a verified successful publish.
# must be called between readingsBeginUpdate/readingsEndUpdate.
#
sub NTFY_RegisterSuccess
{
  my ($hash, $msg, $data) = @_;
  my $name = $hash->{NAME};

  my $nrPublishedMessages = ReadingsVal($name, "nrPublishedMessages", 0) + 1;

  readingsBulkUpdateIfChanged($hash, "nrPublishedMessages", $nrPublishedMessages);
  readingsBulkUpdateIfChanged($hash, "lastUsedTopic", join(",", @{$msg->{topics}}));
  readingsBulkUpdateIfChanged($hash, "lastMessageSend", $msg->{text});
  readingsBulkUpdateIfChanged($hash, "lastRawMessage", $data);
  readingsBulkUpdateIfChanged($hash, "lastError", "");

  my $prio = $msg->{priority};
  if ($prio == PRIO_MAX)
  {
    readingsBulkUpdateIfChanged($hash, "lastUsedPriority", "max");
  }
  elsif ($prio == PRIO_HIGH)
  {
    readingsBulkUpdateIfChanged($hash, "lastUsedPriority", "high");
  }
  elsif ($prio == PRIO_DEFAULT)
  {
    readingsBulkUpdateIfChanged($hash, "lastUsedPriority", "default");
  }
  elsif ($prio == PRIO_LOW)
  {
    readingsBulkUpdateIfChanged($hash, "lastUsedPriority", "low");
  }
  elsif ($prio == PRIO_MIN)
  {
    readingsBulkUpdateIfChanged($hash, "lastUsedPriority", "min");
  }

  # reset the failure tracking once the channel works again
  if (ReadingsVal($name, "consecutiveFailures", 0) > 0)
  {
    readingsBulkUpdateIfChanged($hash, "consecutiveFailures", 0);
    readingsBulkUpdateIfChanged($hash, "state", "passive");
  }

  return;
}

#
# register a final publish failure (not retryable or retries exhausted).
# raises a critical alert once failureThreshold consecutive failures
# have been reached.
# must be called between readingsBeginUpdate/readingsEndUpdate.
#
sub NTFY_RegisterFailure
{
  my ($hash, $topic) = @_;
  my $name = $hash->{NAME};

  my $consecutiveFailures = ReadingsVal($name, "consecutiveFailures", 0) + 1;
  my $failureThreshold = AttrVal($name, "failureThreshold", 3);

  readingsBulkUpdateIfChanged($hash, "consecutiveFailures", $consecutiveFailures);
  if ($consecutiveFailures == $failureThreshold)
  {
    Log3 $name, 0,
      "NTFY-CLIENT: publishing to topic '$topic' failed " .
      $consecutiveFailures . " times in a row - check the ntfy server";
    readingsBulkUpdateIfChanged($hash, "state", "error");
  }

  return;
}

sub NTFY_Create_Msg_From_Arguments
{
  my $hash = shift;
  my $name = shift;
  my @args = @_;

  my @topics;
  my @attachments;
  my @keywords;
  my $text;
  my $title;
  my $click;
  my $delay;
  my $attachfile;
  my $attachfilename;
  my $icon;
  my @actions;
  my $markdown = AttrVal($name, "defaultMarkdown", undef);
  if (defined($markdown))
  {
    # normalize the attribute value to int 0/1 for the json body
    $markdown = ($markdown eq "1" || $markdown eq "true") ? 1 : 0;
  }
  my $priority = AttrVal($name, "defaultPriority", "default");

  my $string=join(" ",@args);
  my $tmpmessage = $string =~ s/\\n/\x0a/rg;
  NTFY_LOG(LOG_DEBUG,"create:" . $tmpmessage);
  @args=parse_line(' ',0,$tmpmessage);

  for my $a (@args)
  {
    if (substr($a,0,1) eq "@")
    {
      push(@topics, substr($a,1,length($a)));
    }
    elsif (substr($a,0,1) eq "#" && length($a) > 1)
    {
      # a bare # (e.g. a markdown heading split on its space) stays text
      push(@keywords, substr($a,1,length($a)));
    }
    elsif (substr($a,0,1) eq "!")
    {
      $priority=lc(substr($a,1,length($a)));
    }
    elsif (substr($a,0,1) eq "*" && length($a) > 1 && substr($a,1,1) ne "*"
           && substr($a,-1) ne "*")
    {
      # *Title is the title; *text* and **text** are markdown emphasis
      $title=substr($a,1,length($a));
    }
    elsif ($a =~ /^click=(.+)$/)
    {
      $click = $1;
    }
    elsif ($a =~ /^markdown=(.+)$/)
    {
      $markdown = ($1 eq "true" || $1 eq "1") ? 1 : 0;
    }
    elsif ($a =~ /^delay=(.+)$/)
    {
      $delay = $1;
    }
    elsif ($a =~ /^attach=(.+)$/)
    {
      push(@attachments, { url => $1 });
    }
    elsif ($a =~ /^attachfile=(.+)$/)
    {
      $attachfile = $1;
    }
    elsif ($a =~ /^icon=(.+)$/)
    {
      $icon = $1;
    }
    elsif ($a =~ /^action=(.+)$/)
    {
      push(@actions, $1);
    }
    else 
    {
      $text .= $a . " ";
    }
  }
  chop $text if defined($text);
  
  if ($priority eq "default")
      {
        $priority=PRIO_DEFAULT;
      }
      elsif($priority eq "max")
      {
        $priority=PRIO_MAX;
      }
      elsif($priority eq "high")
      {
        $priority=PRIO_HIGH;
      }
      elsif($priority eq "low")
      {
        $priority=PRIO_LOW;
      }
      elsif($priority eq "min")
      {
        $priority=PRIO_MIN;
      }
      else 
      {
        $priority=PRIO_DEFAULT;
      }


  if (@topics == 0)
  {
    my $defaultTopic = AttrVal($name, "defaultTopic",undef);
    if (!defined($defaultTopic))
    {
      NTFY_LOG(LOG_WARNING, "no topic and no default topic given, can not publish");
      return;
    }
    else
    {
      push(@topics, $defaultTopic);
    }
  }

  if (defined($attachfile))
  {
    # read the file content once here, it is sent as the raw request
    # body for every topic this message is published to
    $attachfilename = $attachfile;
    $attachfilename =~ s{.*/}{};

    if (!-f $attachfile)
    {
      NTFY_LOG(LOG_ERROR,
               "attachfile '$attachfile' is not a regular file, " .
               "can not publish");
      readingsBeginUpdate($hash);
      readingsBulkUpdateIfChanged($hash, "lastError",
                                  "attachfile '$attachfile' is not a regular file");
      readingsEndUpdate($hash, 1);
      return;
    }

    if (open(my $fh, "<:raw", $attachfile))
    {
      $attachfile = do { local $/; <$fh> } // "";
      close($fh);
    }
    else
    {
      NTFY_LOG(LOG_ERROR, "can not read attachfile '$attachfile': $!, " .
                          "can not publish");
      readingsBeginUpdate($hash);
      readingsBulkUpdateIfChanged($hash, "lastError",
                                  "can not read attachfile '$attachfile': $!");
      readingsEndUpdate($hash, 1);
      return;
    }
  }

  my @parsedActions;
  for my $act (@actions)
  {
    if ($act =~ /^(view|broadcast|http|copy):([^:]*):(.+)$/)
    {
      # tokens are space split, a %20 in the label is a space.
      # grab all captures first: s/// below would reset them
      my $type  = $1;
      my $label = $2;
      my $value = $3;
      $label =~ s/%20/ /g;
      push(@parsedActions,
           { action => { type => $type, label => $label, value => $value } });
    }
    else
    {
      NTFY_LOG(LOG_WARNING,
               "invalid action '$act', expected " .
               "type:label:value (types: view, broadcast, http, copy), ignored");
    }
  }
  if (@parsedActions > 3)
  {
    NTFY_LOG(LOG_WARNING,
             "more than 3 actions given, only the first 3 are sent");
    @parsedActions = @parsedActions[0..2];
  }

  if (!defined($text) && !defined($attachfile) && !@attachments)
  {
    NTFY_LOG(LOG_ERROR,
             "no message text and no attachment given, can not publish");
    readingsBeginUpdate($hash);
    readingsBulkUpdateIfChanged($hash, "lastError",
                                "no message text and no attachment given");
    readingsEndUpdate($hash, 1);
    return;
  }
  if (!defined($text) && !defined($attachfile))
  {
    # ntfy requires the message field; an empty message is fine
    # when a url attachment carries the content
    $text = "";
  }

  my $msg = 
  {
      topics => \@topics,
      title => $title,
      keywords => \@keywords,
      attachments => \@attachments,
      priority => $priority,
      click => $click,
      markdown => $markdown,
      delay => $delay,
      attachfile => $attachfile,
      attachfilename => $attachfilename,
      icon => $icon,
      actions => \@parsedActions,
      text => $text
  };
  
  return $msg;
}

sub NTFY_Set 
{
    my ( $hash, $name, $cmd, @args ) = @_;
    
    if ($cmd eq "publish" )
    {
        NTFY_LOG(LOG_DEBUG, "full command: " . join(' ', @args));
        my $msg = NTFY_Create_Msg_From_Arguments($hash, $name,@args);
        NTFY_Publish_Msg($hash, $msg) unless !defined($msg);

        return undef;
    }
    elsif ($cmd eq "subscribe")
    {
        NTFY_LOG(LOG_DEBUG, "full command: " . join(' ', @args));
        NTFY_newSubscription($hash, $args[0]);
    }
    else
    {
        return "Unknown argument $cmd, choose one of publish subscribe"
    }

}

sub NTFY_Attr
{
  my ( $cmd, $name, $aName, $aValue ) = @_;

  # pick up changes to sslVerify so that the next request uses them
  if ($aName eq "sslVerify" && exists($defs{$name}))
  {
    my $hash = $defs{$name};
    $hash->{sslargs} = NTFY_Build_SSL_Args($hash);
  }

  return undef;
}

#
# Process the incoming notifications/ messages
#
sub NTFY_Process_Message
{
    my $hash = shift;
    my $msg  = shift;

    my $msgData = from_json($msg);

    return unless $msgData->{event} eq "message";

    my $nrReceivedMessages = ReadingsVal($hash->{NAME}, "nrReceivedMessages", 0);
    $nrReceivedMessages++;

    readingsBeginUpdate($hash);
    readingsBulkUpdateIfChanged($hash,"nrReceivedMessages",$nrReceivedMessages);
    readingsBulkUpdateIfChanged($hash,"lastReceivedTopic",$msgData->{topic}) unless !$msgData->{topic};
    readingsBulkUpdateIfChanged($hash,"lastReceivedTitle",$msgData->{title}) unless !$msgData->{title};
    readingsBulkUpdateIfChanged($hash,"lastReceivedData", $msgData->{message}) unless !$msgData->{message};
    readingsBulkUpdateIfChanged($hash,"lastReceivedRawMessage", $msg);
    readingsEndUpdate($hash,1);


}

#
# Parse incoming notifications from websocket clients
#
sub NTFY_Parse ($$)
{
	my ( $ioHash, $message) = @_;

  return unless (substr($message,0,5) eq "NTFY:");

  $message=~/^NTFY:(.*)---(.*)$/;

  my $server = $1;
  my $msg = $2;

  if(my $hash = $modules{NTFY_CLIENT}{defptr}{$server}) 
	{
    NTFY_Update_Subscriptions_Readings($hash);
    NTFY_Process_Message($hash, $msg);
    return $hash->{NAME};
  }

	return;
}

sub NTFY_Delete
{
    my ( $hash, $name ) = @_;

    #we need to delete all topic devices
    for my $k (keys %{$modules{NTFY_TOPIC}{defptr}})
    {
      $k=~/^(.*)_(.*)$/;
      my $h = $modules{NTFY_TOPIC}{defptr}{$k};
      fhem("delete " . $h->{NAME});
    }
}

1;

#########################################

=pod

=item summary A module for pushing and receiving notifications from an ntfy.sh compatible server

=item summary_DE Ein module zu senden und empfangen von Benachrichtigungen über einen ntfy.sh kompatiblen server

=begin html

  <h3>NTFY_CLIENT</h3>
  <a id="NTFY_CLIENT"></a>
  <br/>
  NTFY_CLIENT is a module for connecting to an <a href="https://nfy.sh">ntfy.sh</a> compatible server. <br/> 
  It supports <a href="https://nfy.sh">ntfy.sh</a> in the cloud but also self-hosted instances as long as 
  the fhem server is able to connect to it. <br/>

  <h4>Wiki</h4>
  The wiki for this module can be found <a href="https://rm.byterazor.de/projects/fhem-ntfy/wiki">here</a>.

  <h4>Integration with globalMSG</h4>
  This module integrates with the fhem <a href="#MSG">messaging system</a>. <br/>
  To use it you have to set the <code>msgCmdPush</code> attribute of the 
  <code>globalMSG</code> device to someting like <br/>
  <code>set &#37;DEVICE&#37; publish @&#37;RECIPIENT&#37; !&#37;PRIORITY&#37; *&#37;TITLE&#37; &#37;MSG&#37;</code>
  <br/>
  After that you can use the <code>msg</code> to send out notifications to topics configured within devices.
  <br/>
  Please look for the <a href="#MSG">MSG</a> documentation for more information.


  <a id="NTFY_CLIENT-define"></a>
  <h4>Define</h4>
  <code>define NTFY0 NTFY_CLIENT 	&#60;url&#62; password=&#60;password&#62; user=&#60;user&#62;</code>

  <dl>
    <dt><b>url</b></dt>
    <dd>The url to the ntfy.sh compatible server. This parameter is <b>mandatory</b>.</dd>
    <dt><b>password</b></dt>
    <dd>If you have an account at one ntfy server you can put the password in here. This parameter is optional.</dd>
    <dt><b>user</b></dt>
    <dd>If you have an account at one ntfy server you can put the username in here. This parameter is optional.</dd>
  </dl>

  If you want to use token authentication just set the token as the password and ignore the user parameter.

  <a id="NTFY_CLIENT-set"></a>
  <h4>Set</h4>
  The module supports the following set commands 
  <dl>
    <dt><b>publish</b></dt>
    <dd>
      This set command publishes a notification through the configured ntfy server. <br/>
      <code>set publish @fhem-topic #keyword !high *title this is my message</code><br/>
      The following key tags are supported right now
      <ul>
        <li>@ - identifies a topic. Can be used multiple times.</li>
        <li># - a ntfy keyword. Can be used multiple times.</li>
        <li>! - the priority. The last mentioned priority wins. (max, high, default, low, min) </li>
        <li>* - the title of the notification. The last mentioned title wins. </li>
      </ul>
      Everything without a prefix is considered the messages and is concatenated.<br/>
      The server response is verified: only an HTTP 2xx status counts as a successfully
      published message. Failures are logged and, for transient errors (timeout,
      connection refused, HTTP 429 or 5xx), retried with exponential backoff.
    </dd>
    <dt><b>subscribe</b></dt>
    <dd>
    This set command subscribes to the specified topic on the configured ntfy server.
    For this the client adds a NTFY_TOPIC device which is responsible for the websocket 
    management. Message processing is done in NTFY_CLIENT.
    </dd>
  </dl>
  
  <a id="NTFY_CLIENT-get"></a>
  <h4>Get</h4>
  No get commands supported yet.

  <a id="NTFY_CLIENT-attrib"></a>
  <h4>Attributes</h4>
  <dl>
    <dt><b>defaultTopic</b></dt>
    <dd>
      Sets the default topic used if no topic is provided within the publish string.
    </dd>
    <dt><b>defaultPriority</b></dt>
    <dd>
      Sets the default priority used if no priority is provided within the publish string. 
      Values: (max, high, default, low, min)
    </dd>
    <dt><b>sslVerify</b></dt>
    <dd>
      Verifies the TLS server certificate for HTTPS servers. <b>Enabled by default</b>.
      If you run a self-hosted server with a self-signed certificate, set this attribute
      to <code>0</code> to turn verification off. Note that this weakens security:
      without certificate verification, the connection is not protected against
      man-in-the-middle attacks.
    </dd>
    <dt><b>authMode</b></dt>
    <dd>
      How the credentials are sent to the server: <code>bearer</code> (default) sends them
      in the <code>Authorization</code> header - <code>Basic</code> if a username is
      configured, <code>Bearer</code> with the password as token otherwise - while
      <code>query</code> sends them in the legacy <code>?auth=...</code> query parameter.
    </dd>
    <dt><b>retryCount</b></dt>
    <dd>
      How many times a publish is retried after a transient failure (timeout, connection
      refused, TLS handshake failure, HTTP 429 or 5xx). Retries happen with exponential
      backoff (1s, 2s, 4s, ...). Persistent errors such as HTTP 400/401/403/404 are never
      retried. Default: 3.
    </dd>
    <dt><b>failureThreshold</b></dt>
    <dd>
      Once this number of consecutive publish failures is reached, a critical message is
      written to the log and the device state changes to <code>error</code>. The counter
      resets as soon as a publish succeeds again. Default: 3.
    </dd>
    <dt><b>timeout</b></dt>
    <dd>
      Timeout of the HTTP requests in seconds. Default: 5.
    </dd>
    <dt><b>httpLoglevel</b></dt>
    <dd>
      Log level at which the HTTP responses (status code, transport errors and the first
      200 bytes of the response body) are logged. Default: 4.
    </dd>
  </dl>

=end html

=begin html_DE

 <h3>NTFY_CLIENT</h3>
 <a id="NTFY_CLIENT"></a>
 blabla

=end html_DE

=cut