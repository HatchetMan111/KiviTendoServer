#!/usr/bin/perl
# =============================================================================
#  Kivitendo-Proxmox – Datenbank-Bootstrap (Auth-DB, Mandant, Admin-Benutzer)
#
#  Läuft im Container als www-data aus /var/www/kivitendo-erp/scripts/.
#  Idempotent – auch für --update geeignet:
#    1. Auth-Datenbank (kivitendo_auth): Schema anlegen + offene Upgrades
#    2. Mandanten-Datenbank (kivitendo): Basisschema + Kontenrahmen + Upgrades
#    3. Mandant, Admin-Benutzer, Gruppe "Vollzugriff", Rechte, Employee
#  Das Admin-Passwort wird nur bei Neuanlage gesetzt (oder mit
#  KIVI_RESET_PASSWORD=1). Die Logik folgt dem offiziellen Test-Setup aus
#  t/000setup_database.t (Reihenfolge: Auth-Schema -> Auth-Upgrades ->
#  Basisschema -> Mandant/User -> Datenbank-Upgrades -> Feature-Defaults).
# =============================================================================
use strict;
use warnings;
no warnings 'once';
use utf8;

BEGIN {
  use FindBin;
  unshift(@INC, $FindBin::Bin . '/../modules/override');
  push   (@INC, $FindBin::Bin . '/..');
  push   (@INC, $FindBin::Bin . '/../modules/fallback');
}

use CGI qw(-no_xhtml);
use DBI;
use SL::Auth;
use SL::Auth::Password;
use SL::DBConnect;
use SL::DBUpgrade2;
use SL::Form;
use SL::InstanceConfiguration;
use SL::Layout::None;
use SL::Locale;
use SL::LXDebug;
use SL::LxOfficeConf;
use SL::Request;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
$| = 1;

my $admin_login    = $ENV{KIVI_ADMIN_USER} || 'admin';
my $admin_password = defined $ENV{KIVI_ADMIN_PASSWORD} ? $ENV{KIVI_ADMIN_PASSWORD} : '';
my $client_name    = $ENV{KIVI_CLIENT_NAME} || 'Kivitendo';
my $chart          = $ENV{KIVI_CHART} || 'Germany-DATEV-SKR03EU';
my $dataset_db     = $ENV{KIVI_DATASET_DB} || 'kivitendo';
my $reset_password = ($ENV{KIVI_RESET_PASSWORD} || '') eq '1';
my $superuser_ok   = ($ENV{KIVI_SUPERUSER_UPGRADES_READY} || '') eq '1';

sub info_msg { print "==> $_[0]\n"; }
sub die_msg  { print STDERR "FEHLER: $_[0]\n"; exit 1; }

# Im Anwendungsverzeichnis arbeiten (relative Pfade wie sql/lx-office.sql,
# config/kivitendo.conf, VERSION werden von Kivitendo relativ zum CWD erwartet).
chdir("$FindBin::Bin/..") or die_msg("chdir ins Kivitendo-Verzeichnis fehlgeschlagen: $!");

SL::LxOfficeConf->read;

my $db_cfg = $::lx_office_conf{'authentication/database'} || {};
die_msg("config/kivitendo.conf: Abschnitt [authentication/database] fehlt")
  unless $db_cfg->{db} && $db_cfg->{user};

my $db_host     = $db_cfg->{host} || '127.0.0.1';
my $db_port     = $db_cfg->{port} || 5432;
my $db_user     = $db_cfg->{user};
my $db_password = defined $db_cfg->{password} ? $db_cfg->{password} : '';
my $auth_db     = $db_cfg->{db};

my $chart_file = "sql/${chart}-chart.sql";
die_msg("Unbekannter Kontenrahmen '$chart' ($chart_file fehlt)") unless -f $chart_file;

package main;

$::lxdebug = LXDebug->new(target => LXDebug::STDERR_TARGET);
$::lxdebug->disable_sub_tracing;
$::locale        = Locale->new('de');
$::form          = Form->new('');
$::form->{login} = $admin_login;
$::form->{defaultcurrency} = 'EUR';
$::request       = SL::Request->new(
  cgi    => CGI->new({}),
  layout => SL::Layout::None->new,
);
$::auth          = SL::Auth->new;
$::instance_conf = SL::InstanceConfiguration->new;

# ---------------------------------------------------------------------------
# 1) Auth-Datenbank: Schema + Upgrades
# ---------------------------------------------------------------------------
my $auth_dbh = $::auth->dbconnect(1);
die_msg("Keine Verbindung zur Auth-Datenbank '$auth_db' ($db_host:$db_port): " . ($DBI::errstr // 'unbekannt'))
  unless $auth_dbh;

my ($auth_ready) = $auth_dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'auth' AND table_name = 'user'
});

if (!$auth_ready) {
  info_msg("Lege Auth-Schema in '$auth_db' an (sql/auth_db.sql) ...");
  my $updater = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, auth => 1);
  my $err = $updater->process_query($auth_dbh, 'sql/auth_db.sql');
  die_msg("Auth-Schema (sql/auth_db.sql) fehlgeschlagen: $err") if $err;
}

info_msg("Wende Auth-Datenbank-Upgrades an ...");
my $auth_upgrader = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, auth => 1, silent => 1);
$auth_upgrader->parse_dbupdate_controls;
my @auth_pending = $auth_upgrader->unapplied_upgrade_scripts($auth_dbh);
for my $control (@auth_pending) {
  info_msg("  Auth-Upgrade: $control->{file}");
  my $err = $auth_upgrader->process_file($auth_dbh, "sql/Pg-upgrade2-auth/$control->{file}", $control);
  die_msg("Auth-Upgrade $control->{file} fehlgeschlagen: $err") if $err;
}
my @auth_left = $auth_upgrader->unapplied_upgrade_scripts($auth_dbh);
die_msg("Auth-Upgrades nicht vollständig angewendet: " . join(', ', map { $_->{file} } @auth_left)) if @auth_left;

# ---------------------------------------------------------------------------
# 2) Mandanten-Datenbank: Basisschema + Kontenrahmen
# ---------------------------------------------------------------------------
my $dsn = "dbi:Pg:dbname=$dataset_db;host=$db_host;port=$db_port";
my $dbh = SL::DBConnect->connect($dsn, $db_user, $db_password, SL::DBConnect->get_options());
die_msg("Keine Verbindung zur Mandanten-Datenbank '$dataset_db' ($db_host:$db_port): " . ($DBI::errstr // 'unbekannt'))
  unless $dbh;

my ($dataset_ready) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'defaults'
});

if (!$dataset_ready) {
  info_msg("Lege Basisschema in '$dataset_db' an (sql/lx-office.sql) ...");
  my $updater = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, silent => 1);
  my $err = $updater->process_query($dbh, 'sql/lx-office.sql');
  die_msg("Basisschema (sql/lx-office.sql) fehlgeschlagen: $err") if $err;

  info_msg("Importiere Kontenrahmen '$chart' ...");
  $err = $updater->process_query($dbh, $chart_file);
  die_msg("Kontenrahmen '$chart' ($chart_file) fehlgeschlagen: $err") if $err;

  $dbh->do(q{
    UPDATE defaults
       SET coa = ?, accounting_method = 'cash', profit_determination = 'income',
           inventory_system = 'periodic', curr = 'EUR'
  }, undef, $chart) or die_msg("defaults-Initialisierung fehlgeschlagen: " . $dbh->errstr);
}

my ($has_schema_info) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'schema_info'
});
if (!$has_schema_info) {
  $dbh->do(q{
    CREATE TABLE schema_info (
      tag   text,
      login text,
      itime timestamp DEFAULT now(),
      PRIMARY KEY (tag)
    )
  }) or die_msg("schema_info konnte nicht angelegt werden: " . $dbh->errstr);
}

# ---------------------------------------------------------------------------
# 3) Mandant, Admin-Benutzer, Gruppe, Rechte (in der Auth-DB)
# ---------------------------------------------------------------------------
my ($client_id) = $auth_dbh->selectrow_array(
  q{SELECT id FROM auth.clients WHERE dbhost = ? AND dbport = ? AND dbname = ?},
  undef, $db_host, $db_port, $dataset_db
);

if (!$client_id) {
  ($client_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth.clients (name, dbhost, dbport, dbname, dbuser, dbpasswd, is_default)
      VALUES (?, ?, ?, ?, ?, ?, TRUE) RETURNING id},
    undef, $client_name, $db_host, $db_port, $dataset_db, $db_user, $db_password
  );
  die_msg("Mandant konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $client_id;
  info_msg("Mandant '$client_name' angelegt (ID $client_id).");
} else {
  my ($old_name) = $auth_dbh->selectrow_array(q{SELECT name FROM auth.clients WHERE id = ?}, undef, $client_id);
  if (defined $old_name && $old_name ne $client_name) {
    my $renamed = eval { $auth_dbh->do(q{UPDATE auth.clients SET name = ? WHERE id = ?}, undef, $client_name, $client_id); 1 };
    info_msg($renamed ? "Mandantenname auf '$client_name' aktualisiert." : "Hinweis: Mandantenname konnte nicht auf '$client_name' geändert werden (evtl. bereits vergeben).");
  }
}

my ($default_client) = $auth_dbh->selectrow_array(q{SELECT id FROM auth.clients WHERE is_default = TRUE LIMIT 1});
if (!$default_client) {
  $auth_dbh->do(q{UPDATE auth.clients SET is_default = TRUE WHERE id = ?}, undef, $client_id)
    or die_msg("Mandant konnte nicht als Standard gesetzt werden: " . $auth_dbh->errstr);
}

my ($user_id) = $auth_dbh->selectrow_array(q{SELECT id FROM auth."user" WHERE login = ?}, undef, $admin_login);
if (!$user_id) {
  die_msg("Kein Admin-Passwort übergeben (KIVI_ADMIN_PASSWORD ist leer).") unless length $admin_password;
  my $hash = SL::Auth::Password->hash(login => $admin_login, password => $admin_password);
  ($user_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth."user" (login, password) VALUES (?, ?) RETURNING id},
    undef, $admin_login, $hash
  );
  die_msg("Admin-Benutzer konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $user_id;
  info_msg("Admin-Benutzer '$admin_login' angelegt (ID $user_id).");
} elsif ($reset_password) {
  die_msg("Kein neues Admin-Passwort übergeben (KIVI_ADMIN_PASSWORD ist leer).") unless length $admin_password;
  my $hash = SL::Auth::Password->hash(login => $admin_login, password => $admin_password);
  $auth_dbh->do(q{UPDATE auth."user" SET password = ? WHERE id = ?}, undef, $hash, $user_id)
    or die_msg("Admin-Passwort konnte nicht geändert werden: " . $auth_dbh->errstr);
  info_msg("Admin-Passwort für '$admin_login' zurückgesetzt.");
}

my ($group_id) = $auth_dbh->selectrow_array(q{SELECT id FROM auth."group" WHERE name = ?}, undef, 'Vollzugriff');
if (!$group_id) {
  ($group_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth."group" (name, description) VALUES (?, ?) RETURNING id},
    undef, 'Vollzugriff', 'Vollzugriff (alle Rechte)'
  );
  die_msg("Gruppe konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $group_id;
  info_msg("Gruppe 'Vollzugriff' angelegt (ID $group_id).");
}

for my $link (
  [ 'auth.clients_users',  'client_id', 'user_id',  $client_id, $user_id ],
  [ 'auth.clients_groups', 'client_id', 'group_id', $client_id, $group_id ],
  [ 'auth.user_group',     'user_id',   'group_id', $user_id,   $group_id ],
) {
  my ($table, $col1, $col2, $v1, $v2) = @$link;
  my ($exists) = $auth_dbh->selectrow_array(
    "SELECT 1 FROM $table WHERE $col1 = ? AND $col2 = ?", undef, $v1, $v2
  );
  next if $exists;
  $auth_dbh->do("INSERT INTO $table ($col1, $col2) VALUES (?, ?)", undef, $v1, $v2)
    or die_msg("Verknüpfung in $table fehlgeschlagen: " . $auth_dbh->errstr);
}

my @rights = $::auth->all_rights;
my $added_rights = 0;
for my $right (@rights) {
  my ($exists) = $auth_dbh->selectrow_array(
    q{SELECT 1 FROM auth.group_rights WHERE group_id = ? AND "right" = ?},
    undef, $group_id, $right
  );
  next if $exists;
  $auth_dbh->do(
    q{INSERT INTO auth.group_rights (group_id, "right", granted) VALUES (?, ?, TRUE)},
    undef, $group_id, $right
  ) or die_msg("Recht '$right' konnte nicht gesetzt werden: " . $auth_dbh->errstr);
  $added_rights++;
}
info_msg(scalar(@rights) . " Rechte geprüft, $added_rights neu gesetzt.");

my ($cfg_count) = $auth_dbh->selectrow_array(
  q{SELECT COUNT(*) FROM auth.user_config WHERE user_id = ?}, undef, $user_id
);
if (!$cfg_count) {
  my %config = (
    default_printer_id       => '',
    template_format          => '',
    default_media            => '',
    email                    => 'admin@localhost',
    tel                      => '',
    dateformat               => 'dd.mm.yy',
    show_form_details        => '',
    name                     => 'Administrator',
    signature                => '',
    hide_cvar_search_options => '',
    numberformat             => '1.000,00',
    favorites                => '',
    copies                   => '',
    menustyle                => 'v3',
    fax                      => '',
    stylesheet               => 'design40.css',
    mandatory_departments    => 0,
    countrycode              => 'de',
  );
  my $sth = $auth_dbh->prepare(q{INSERT INTO auth.user_config (user_id, cfg_key, cfg_value) VALUES (?, ?, ?)})
    or die_msg("user_config prepare fehlgeschlagen: " . $auth_dbh->errstr);
  for my $key (sort keys %config) {
    $sth->execute($user_id, $key, $config{$key})
      or die_msg("user_config '$key' fehlgeschlagen: " . $sth->errstr);
  }
  $sth->finish;
}

# Task-Server soll Hintergrundjobs für diesen Mandanten ausführen
$auth_dbh->do(
  q{UPDATE auth.clients SET task_server_user_id = ? WHERE id = ? AND task_server_user_id IS NULL},
  undef, $user_id, $client_id
) or die_msg("task_server_user_id konnte nicht gesetzt werden: " . $auth_dbh->errstr);

my $client = $::auth->set_client($client_id);
die_msg("Mandant $client_id konnte nicht geladen werden.") unless $client;

%::myconfig = $::auth->read_user(login => $admin_login);
for my $key (qw(dbhost dbport dbname dbuser dbpasswd)) {
  $::myconfig{$key} = {
    dbhost => $db_host, dbport => $db_port, dbname => $dataset_db,
    dbuser => $db_user, dbpasswd => $db_password,
  }->{$key};
}
$::form->{$_} = $::myconfig{$_} for qw(dbhost dbport dbname dbuser dbpasswd);
$::form->{dbconnect} = $dsn;

my ($emp_id) = $dbh->selectrow_array(q{SELECT id FROM employee WHERE login = ?}, undef, $admin_login);
if (!$emp_id) {
  $dbh->do(q{INSERT INTO employee (login, name) VALUES (?, ?)}, undef, $admin_login, 'Administrator')
    or die_msg("Employee '$admin_login' konnte nicht angelegt werden: " . $dbh->errstr);
}

# ---------------------------------------------------------------------------
# 4) Datenbank-Upgrades der Mandanten-DB
# ---------------------------------------------------------------------------
info_msg("Wende Datenbank-Upgrades auf '$dataset_db' an ...");
my $upgrader = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, silent => 1);
$upgrader->parse_dbupdate_controls;
my @pending = $upgrader->unapplied_upgrade_scripts($dbh);
info_msg(scalar(@pending) . " Upgrade(s) ausstehend.");

for my $control (@pending) {
  if ($control->{superuser_privileges}) {
    if (!$superuser_ok) {
      die_msg("Upgrade $control->{file} benötigt Superuser-Rechte (CREATE EXTENSION) – KIVI_SUPERUSER_UPGRADES_READY ist nicht gesetzt.");
    }
    info_msg("  Upgrade $control->{file}: Extension wurde vorab als postgres angelegt – wird als erledigt markiert.");
    $dbh->do(q{INSERT INTO schema_info (tag, login) VALUES (?, ?)}, undef, $control->{tag}, $admin_login)
      or die_msg("schema_info-Eintrag für $control->{tag} fehlgeschlagen: " . $dbh->errstr);
    next;
  }
  info_msg("  DB-Upgrade: $control->{file}");
  my $err = $upgrader->process_file($dbh, "sql/Pg-upgrade2/$control->{file}", $control);
  die_msg("DB-Upgrade $control->{file} fehlgeschlagen: $err") if $err;
}
my @left = $upgrader->unapplied_upgrade_scripts($dbh);
die_msg("Datenbank-Upgrades nicht vollständig angewendet: " . join(', ', map { $_->{file} } @left)) if @left;

# ---------------------------------------------------------------------------
# 5) Feature-Defaults + Basiswährung (wie SL::User::dbcreate)
# ---------------------------------------------------------------------------
my ($has_currencies) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'currencies'
});
if ($has_currencies) {
  my ($eur_id) = $dbh->selectrow_array(q{SELECT id FROM currencies WHERE name = ?}, undef, 'EUR');
  if (!$eur_id) {
    ($eur_id) = $dbh->selectrow_array(q{INSERT INTO currencies (name) VALUES (?) RETURNING id}, undef, 'EUR');
  }
  $dbh->do(q{
    UPDATE defaults
       SET accounting_method = 'cash', profit_determination = 'income',
           inventory_system = 'periodic', precision = 0.01, currency_id = ?,
           feature_balance = TRUE, feature_datev = TRUE, feature_erfolgsrechnung = FALSE,
           feature_eurechnung = TRUE, feature_ustva = TRUE
  }, undef, $eur_id) or die_msg("Feature-Defaults konnten nicht gesetzt werden: " . $dbh->errstr);
} else {
  info_msg("Hinweis: currencies-Tabelle fehlt nach Upgrades – Feature-Defaults nicht gesetzt.");
}


info_msg("Bootstrap fertig: Mandant '$client_name' (ID $client_id), Admin '$admin_login' (ID $user_id), Kontenrahmen $chart.");
exit 0;
