@REM run the app - log into TMB and download JSON dump
node src/app.js

@REM ensure clean slate by deleting any existing repo folder
if exist repo rmdir /s /q repo

@REM clone the site github pages repo
git clone https://github.com/bffs-wow/loot.git repo
@REM git clone https://github.com/bffs-wow/firelands.git repo
cd repo
git checkout gh-pages

@REM copy the downloaded data into the repo
copy ..\temp\tmb-data.json assets\tmb-data.json

@REM copy the item notes CSV (price overrides) if the export ran
if exist ..\temp\tmb-items.csv copy ..\temp\tmb-items.csv assets\tmb-item-notes.csv

@REM commit & push
git add .
git commit -m "Automated tmb data import"
git push origin

@REM clean up repo folder after successful execution
cd ..
if exist repo rmdir /s /q repo

@REM Uncomment the below to debug issues, it will leave the cmd window open
@REM pause