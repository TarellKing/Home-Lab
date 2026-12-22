<?php
// =============================================================================
// DELIBERATELY VULNERABLE honeypot web app -- Northstar Forge "customer login".
// =============================================================================
// This code is INTENTIONALLY insecure. Do NOT copy it into anything real.
//
// The weakness: the login form interpolates the username/password straight
// into a SQL string, so it is trivially SQL-injectable, e.g.
//     username:  admin' -- 
//     username:  ' OR '1'='1
//     username:  ' UNION SELECT id,username,password FROM users -- 
// Every attempted query is written to stderr (-> container logs -> Datadog),
// and webapp-db's general query log captures it on the database side too.
// =============================================================================

$host = getenv('DB_HOST') ?: '172.17.0.1';   // docker0 gateway -> host-published DB port
$user = getenv('DB_USER') ?: 'root';
$pass = getenv('DB_PASS') ?: 'root123';       // weak DB password (bait)
$db   = getenv('DB_NAME') ?: 'appdb';

$msg = '';
$class = '';
if (isset($_POST['username'])) {
    $u = $_POST['username'];
    $p = $_POST['password'];

    // *** VULNERABILITY: raw interpolation, no parameterization, no escaping. ***
    $sql = "SELECT id, username, role FROM users WHERE username = '$u' AND password = '$p'";
    error_log("[sqli-webapp] LOGIN_QUERY: $sql");

    $mysqli = @new mysqli($host, $user, $pass, $db);
    if ($mysqli->connect_errno) {
        $msg = 'Service temporarily unavailable.';
        $class = 'err';
        error_log("[sqli-webapp] DB_CONNECT_ERROR: " . $mysqli->connect_error);
    } else {
        $res = $mysqli->query($sql);
        if ($res instanceof mysqli_result && ($row = $res->fetch_assoc())) {
            $msg = "Welcome back, " . htmlspecialchars($row['username']) .
                   " (role: " . htmlspecialchars($row['role']) . ").";
            $class = 'ok';
        } elseif ($res === false) {
            // SQL errors are surfaced verbatim -- helps the attacker, great telemetry.
            $msg = 'Query error: ' . htmlspecialchars($mysqli->error);
            $class = 'err';
        } else {
            $msg = 'Invalid username or password.';
            $class = 'err';
        }
    }
}
?>
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Northstar Forge — Customer Login</title></head>
<body style="font-family:system-ui;max-width:26rem;margin:4rem auto;color:#222">
  <h1>Northstar Forge</h1>
  <p>Customer account portal. Sign in to manage your orders.</p>
  <?php if ($msg): ?>
    <p style="padding:.6rem .8rem;border-radius:.4rem;background:<?= $class==='ok'?'#e7f6e7':'#fdeaea' ?>"><?= $msg ?></p>
  <?php endif; ?>
  <form method="post">
    <p><label>Username<br><input name="username" style="width:100%;padding:.4rem"></label></p>
    <p><label>Password<br><input name="password" type="password" style="width:100%;padding:.4rem"></label></p>
    <p><button type="submit" style="padding:.5rem 1rem">Sign in</button></p>
  </form>
  <hr>
  <small>Northstar Forge · support@northstar-forge.example</small>
</body>
</html>
