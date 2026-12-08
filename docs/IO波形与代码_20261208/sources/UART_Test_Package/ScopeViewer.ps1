param([switch]$SelfTest,[string]$PreviewPath,[string]$TranscriptPath)
$ErrorActionPreference='Stop'
$script:frame=$null
$script:complete=$null
function Read-ScopeLine([string]$line){
 $p=$line.Trim().Split(',')
 switch($p[0]){
  'BEGIN' {
   if($p.Count -ne 5){throw 'Invalid BEGIN'}
   $n=[int]$p[2];$fs=[int]$p[3]
   if($n -ne 800 -or $fs -ne 20000){throw 'Unsupported frame size/rate'}
   $script:frame=@{Sequence=[int]$p[1];N=$n;Fs=$fs;Demo=([int]$p[4] -eq 1);Samples=[System.Collections.Generic.List[int]]::new()}
  }
  'D' {
   if($null -eq $script:frame){throw 'Data before BEGIN'}
   if($p.Count -ne 3){throw 'Invalid sample'}
   $index=[int]$p[1];$code=[int]$p[2]
   if($index -ne $script:frame.Samples.Count -or $index -ge $script:frame.N -or $code -lt 0 -or $code -gt 4095){throw 'Sample sequence/range error'}
   $script:frame.Samples.Add($code)
  }
  'END' {
   if($null -eq $script:frame -or $p.Count -ne 9 -or $script:frame.Samples.Count -ne $script:frame.N){throw 'Incomplete frame'}
   $stats=$script:frame.Samples | Measure-Object -Minimum -Maximum -Sum
   if([int]$p[1] -ne $stats.Minimum -or [int]$p[2] -ne $stats.Maximum -or [int]$p[3] -ne [math]::Floor($stats.Sum/$script:frame.N)){throw 'Statistics mismatch'}
   $script:frame.Cycles=[uint32]$p[4];$script:frame.Instructions=[uint32]$p[5]
   $script:frame.Peak=[int]$p[6];$script:frame.Overflow=[int]$p[7];$script:frame.BankAck=[int]$p[8]
   $script:frame.Stats=$stats;$script:complete=$script:frame;$script:frame=$null
   return $true
  }
 }
 return $false
}
if($TranscriptPath){
 Get-Content -LiteralPath $TranscriptPath | ForEach-Object{[void](Read-ScopeLine $_)}
 if($null -eq $script:complete){throw 'No complete frame in transcript'}
 if($SelfTest){Write-Output "VIEWER_TRANSCRIPT_PASS samples=$($script:complete.Samples.Count) overflow=$($script:complete.Overflow) ack=$($script:complete.BankAck)";exit}
}
if($SelfTest){
 [void](Read-ScopeLine 'BEGIN,1,800,20000,1')
 for($i=0;$i -lt 800;$i++){[void](Read-ScopeLine "D,$i,1024")}
 if(!(Read-ScopeLine 'END,1024,1024,1024,2000000,1000000,1,0,1')){throw 'No completed frame'}
 $script:frame=$null
 try{[void](Read-ScopeLine 'BEGIN,2,800,20000,0');[void](Read-ScopeLine 'D,1,0');throw 'BAD_INDEX_ACCEPTED'}catch{if($_.Exception.Message -eq 'BAD_INDEX_ACCEPTED'){throw}}
 $script:frame=$null
 try{[void](Read-ScopeLine 'BEGIN,3,800,20000,0');[void](Read-ScopeLine 'END,0,0,0,1,1,1,0,1');throw 'SHORT_FRAME_ACCEPTED'}catch{if($_.Exception.Message -eq 'SHORT_FRAME_ACCEPTED'){throw}}
 Write-Output 'VIEWER_PROTOCOL_TEST_PASS';exit
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms.DataVisualization
$form=New-Object System.Windows.Forms.Form
$form.Text='RISC-V Scope UART Viewer - nominal 1 V full scale'
$form.Size=New-Object System.Drawing.Size(1080,760)
$form.Font=New-Object System.Drawing.Font('Segoe UI',9)
$form.StartPosition='CenterScreen'
$ports=New-Object System.Windows.Forms.ComboBox
$ports.SetBounds(12,12,110,28);$ports.DropDownStyle='DropDownList'
$form.Controls.Add($ports)
function Button([string]$label,[int]$x,[int]$width,[scriptblock]$action){
 $b=New-Object System.Windows.Forms.Button;$b.Text=$label;$b.SetBounds($x,10,$width,30);$b.Add_Click($action);$form.Controls.Add($b);return $b
}
function Refresh-Ports {
 $ports.Items.Clear();[System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object | ForEach-Object{[void]$ports.Items.Add($_)}
 if($ports.Items.Count){$ports.SelectedIndex=0}
}
$script:serial=$null;$script:pending=''
$connect=Button 'Connect' 130 90 {
 try{
  if($script:serial -and $script:serial.IsOpen){$script:serial.Close();$script:serial.Dispose();$script:serial=$null;$connect.Text='Connect';return}
  if(!$ports.SelectedItem){throw 'Select a COM port'}
  $script:serial=[System.IO.Ports.SerialPort]::new([string]$ports.SelectedItem,115200,[System.IO.Ports.Parity]::None,8,[System.IO.Ports.StopBits]::One)
  $script:serial.Handshake='None';$script:serial.DtrEnable=$false;$script:serial.RtsEnable=$false;$script:serial.WriteTimeout=1000
  $script:serial.Open();$script:pending='';$script:frame=$null;$connect.Text='Disconnect'
  $script:serial.Write('h')
 }catch{[void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message)}
}
$refresh=Button 'Refresh' 225 80 {Refresh-Ports}
function Send-Command([string]$c){try{if(!$script:serial -or !$script:serial.IsOpen){throw 'Connect first'};$script:serial.Write($c)}catch{[void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message)}}
$ping=Button 'Ping' 310 70 {Send-Command 'p'}
$status=Button 'Status' 385 70 {Send-Command 's'}
$capture=Button 'Capture 800' 460 110 {if($null -eq $script:frame){Send-Command 'c'}}
$help=Button 'Help' 575 70 {Send-Command 'h'}
$save=Button 'Save CSV' 650 100 {
 if($null -eq $script:complete){[void][System.Windows.Forms.MessageBox]::Show('Capture a complete frame first');return}
 $dialog=New-Object System.Windows.Forms.SaveFileDialog;$dialog.Filter='CSV files|*.csv';$dialog.FileName='scope_frame.csv'
 if($dialog.ShowDialog() -eq 'OK'){
  $f=$script:complete
  0..($f.N-1) | ForEach-Object{[pscustomobject]@{Frame=$f.Sequence;Demo=$f.Demo;SampleRateHz=$f.Fs;Index=$_;TimeMs=($_*1000.0/$f.Fs);ADC12=$f.Samples[$_];NominalVolts=($f.Samples[$_]/4096.0);CaptureCycles=$f.Cycles;Instructions=$f.Instructions;FifoPeak=$f.Peak;Overflow=$f.Overflow;DisplayBankAck=$f.BankAck}} | Export-Csv -LiteralPath $dialog.FileName -NoTypeInformation -Encoding UTF8
 }
}
$info=New-Object System.Windows.Forms.Label;$info.SetBounds(12,49,1030,48)
$info.Text='Close the serial assistant before connecting. Each frame is 40 ms at 20 kS/s; acquisition pauses during transmission.';$form.Controls.Add($info)
$chart=New-Object System.Windows.Forms.DataVisualization.Charting.Chart
$chart.SetBounds(12,100,1030,390);$chart.Anchor='Top,Left,Right'
$area=New-Object System.Windows.Forms.DataVisualization.Charting.ChartArea
$area.AxisX.Title='Time within frame (ms)';$area.AxisY.Title='Nominal voltage (V, uncalibrated)'
$area.AxisX.Minimum=0;$area.AxisX.Maximum=40;$area.AxisX.Interval=10
$area.AxisY.Minimum=0;$area.AxisY.Maximum=1
$chart.ChartAreas.Add($area)
$series=New-Object System.Windows.Forms.DataVisualization.Charting.Series
$series.ChartType='Line';$series.BorderWidth=2;$chart.Series.Add($series);$form.Controls.Add($chart)
$log=New-Object System.Windows.Forms.TextBox;$log.SetBounds(12,505,1030,200);$log.Multiline=$true;$log.ScrollBars='Vertical';$log.ReadOnly=$true;$log.Anchor='Top,Bottom,Left,Right';$form.Controls.Add($log)
$timer=New-Object System.Windows.Forms.Timer;$timer.Interval=50
$timer.Add_Tick({
 try{
  if(!$script:serial -or !$script:serial.IsOpen){return}
  $script:pending += $script:serial.ReadExisting()
  if($script:pending.Length -gt 100000){throw 'Input buffer too large / wrong firmware'}
  while(($pos=$script:pending.IndexOf("`n")) -ge 0){
   $line=$script:pending.Substring(0,$pos).Trim();$script:pending=$script:pending.Substring($pos+1)
   if(!$line.StartsWith('D,')){$log.AppendText($line+"`r`n")}
   if(Read-ScopeLine $line){
    $f=$script:complete;$series.Points.Clear()
    for($i=0;$i -lt $f.N;$i++){[void]$series.Points.AddXY($i*1000.0/$f.Fs,$f.Samples[$i]/4096.0)}
    $mode=if($f.Demo){'DEMO (not a physical voltage measurement)'}else{'EXTERNAL (uncalibrated)'}
    $cpi=if($f.Instructions){[math]::Round($f.Cycles/[double]$f.Instructions,3)}else{0}
    $info.Text="$mode | min/max/mean code: $($f.Stats.Minimum)/$($f.Stats.Maximum)/$([math]::Floor($f.Stats.Sum/$f.N)) | FIFO peak=$($f.Peak) overflow=$($f.Overflow) bank_ack=$($f.BankAck) | capture CPI=$cpi"
   }
  }
  if($log.TextLength -gt 30000){$log.Text=$log.Text.Substring($log.TextLength-15000)}
 }catch{$log.AppendText('ERROR: '+$_.Exception.Message+"`r`n");$script:frame=$null;$script:pending=''}
})
$form.Add_FormClosing({$timer.Stop();if($script:serial){if($script:serial.IsOpen){$script:serial.Close()};$script:serial.Dispose()}})
Refresh-Ports
if($PreviewPath){
 if($TranscriptPath){
  $info.Text='XSIM DIGITAL MODEL CAPTURE - actual serialized simulation transcript, NOT a board measurement'
  $f=$script:complete
  for($i=0;$i -lt $f.N;$i++){[void]$series.Points.AddXY($i*1000.0/$f.Fs,$f.Samples[$i]/4096.0)}
 }else{
  $info.Text='OFFLINE LAYOUT PREVIEW - synthetic demonstration, no board measurement'
  for($i=0;$i -lt 800;$i++){[void]$series.Points.AddXY($i/20.0, $(if(($i%256) -lt 128){0.25}else{0.75}))}
 }
 $form.Show();$form.Refresh();[System.Windows.Forms.Application]::DoEvents()
 $bitmap=New-Object System.Drawing.Bitmap($form.Width,$form.Height)
 $form.DrawToBitmap($bitmap,(New-Object System.Drawing.Rectangle(0,0,$form.Width,$form.Height)))
 $bitmap.Save($PreviewPath,[System.Drawing.Imaging.ImageFormat]::Png);$bitmap.Dispose();$form.Close();exit
}
$timer.Start();[void]$form.ShowDialog()
